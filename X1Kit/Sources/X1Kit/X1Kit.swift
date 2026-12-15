// X1Kit.swift
//
// This file is part of X1Kit, a swift framework for using the Citrix X1 mouse.
//
// Copyright (c) 2019 Adrian Carpenter
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

// swiftlint:disable line_length

import CoreBluetooth
import Foundation // Review-14 A-F9 pow/backoff

@objc enum X1MouseButton: UInt8 {
    case left = 0
    case right = 1
    case middle = 2
}

@objc protocol X1KitMouseDelegate: AnyObject {
    func connectedStateDidChange(identifier: UUID, isConnected: Bool)
    func mouseDidMove(identifier: UUID, deltaX: Int16, deltaY: Int16)
    func mouseDown(identifier: UUID, button: X1MouseButton)
    func mouseUp(identifier: UUID, button: X1MouseButton)
    func wheelDidScroll(identifier: UUID, deltaZ: Int8)
}

class X1Mouse: NSObject {
    var centralManager: CBCentralManager?
    var x1Array: [CBPeripheral] = []
    @objc weak var delegate: X1KitMouseDelegate?

    static let X1Service = CBUUID(string: "2B080000-BDB5-F6EB-24AE-9D6AB282AB63")
    static let characteristicProtocolMode = CBUUID(string: "2A4E")
    static let characteristicReport = CBUUID(string: "2A4D")
    static let descriptorReportReference = CBUUID(string: "2908")
    static let wheelAndButtonsReport: UInt16 = 0x0101
    static let xyReport: UInt16 = 0x0201

    @objc func start() {
        stopped = false
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    // Review-13 A5: button state is per-peripheral. The old
    // single static meant one mouse's disconnect released and
    // forgot another mouse's held buttons, and simultaneous
    // mice diffed against each other's state.
    var lastButtonsStateByPeripheral: [UUID: UInt8] = [:]
    // Review-14 A-F9: reconnect backoff per peripheral. Immediate
    // reconnect on disconnect/failure spun a tight BLE loop when
    // the mouse was off or out of range.
    var reconnectAttempts: [UUID: Int] = [:]
    var reconnectWorkItems: [UUID: DispatchWorkItem] = [:]
    var stopped = false
    // Review-20 A2: peripherals with a Review-19 read-back
    // in flight. The read-back report carries the mouse's
    // last wheel/xy deltas, not fresh motion — replaying
    // them scrolled/moved the host cursor spuriously on
    // every (re)connect. Only its button state is wanted.
    // Review-22 A5: scoped to the exact wheel/buttons
    // characteristic the read was issued on. A bare per-
    // peripheral flag was cleared by ANY characteristic's
    // error/malformed report (e.g. the xy report), letting
    // the real read-back replay its stale wheel/xy; and a
    // malformed report-reference descriptor on the read-back
    // characteristic never cleared it, eating a genuine
    // report instead.
    var readbackPending: [UUID: ObjectIdentifier] = [:]
    // Review-23 L4: bounded discovery retries per
    // peripheral+stage+object. Discovery errors were
    // ignored outright (guard-else-return), leaving a
    // connected-but-dead mouse whose seeded held buttons
    // never released and which never reconnected.
    var discoveryRetries: [String: Int] = [:]

    // Review-23 L4: retry a failed discovery step twice,
    // then disconnect so the normal disconnect path
    // releases held buttons and reconnects with backoff.
    // Returns true when the caller should re-issue its
    // discovery call.
    func shouldRetryDiscovery(_ peripheral: CBPeripheral,
                              stage: String,
                              object: AnyObject) -> Bool {
        guard !stopped else { return false }
        let key = "\(peripheral.identifier)|\(stage)|\(ObjectIdentifier(object))"
        let attempt = (discoveryRetries[key] ?? 0) + 1
        if attempt <= 2 {
            discoveryRetries[key] = attempt
            return true
        }
        discoveryRetries[key] = nil
        failDiscovery(peripheral)
        return false
    }
    func clearDiscoveryRetries(_ peripheral: CBPeripheral,
                               stage: String,
                               object: AnyObject) {
        discoveryRetries["\(peripheral.identifier)|\(stage)|\(ObjectIdentifier(object))"] = nil
    }
    func failDiscovery(_ peripheral: CBPeripheral) {
        guard !stopped else { return }
        if peripheral.state == .connected || peripheral.state == .connecting {
            // didDisconnectPeripheral releases held buttons
            // and schedules the backoff reconnect. The
            // attempt count is only reset once discovery
            // actually succeeds (see descriptor handling),
            // so a persistently failing discovery backs
            // off instead of looping every second.
            centralManager?.cancelPeripheralConnection(peripheral)
        } else {
            releaseHeldButtons(for: peripheral)
            readbackPending.removeValue(forKey: peripheral.identifier)
            delegate?.connectedStateDidChange(identifier: peripheral.identifier,
                                              isConnected: false)
            scheduleReconnect(peripheral)
        }
    }

    func scheduleReconnect(_ peripheral: CBPeripheral) {
        guard !stopped else { return }
        let attempt = (reconnectAttempts[peripheral.identifier] ?? 0) + 1
        reconnectAttempts[peripheral.identifier] = attempt
        let delay = min(pow(2.0, Double(attempt - 1)), 30.0) // 1,2,4,...30s
        reconnectWorkItems[peripheral.identifier]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.reconnectWorkItems[peripheral.identifier] = nil
            self.centralManager?.connect(peripheral)
        }
        reconnectWorkItems[peripheral.identifier] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func cancelReconnects() {
        for work in reconnectWorkItems.values { work.cancel() }
        reconnectWorkItems.removeAll()
        reconnectAttempts.removeAll()
    }

    // Review-18 A: seed a peripheral's button diff state (see
    // StreamView's connectedStateDidChange). A fresh X1Mouse
    // after a restart swap otherwise diffs the first report
    // against 0 and never reports the release of a button that
    // was held across the swap and let go before any report
    // arrived with it still down.
    @objc func gpSeedButtonsState(_ state: UInt8, identifier: UUID) {
        lastButtonsStateByPeripheral[identifier] = state & 0b111
    }

    func releaseHeldButtons(for peripheral: CBPeripheral) {
        let state = lastButtonsStateByPeripheral[peripheral.identifier] ?? 0
        for bit: UInt8 in 0...2 {
            if state & (1 << bit) != 0,
               let button = X1MouseButton(rawValue: bit) {
                delegate?.mouseUp(identifier: peripheral.identifier, button: button)
            }
        }
        lastButtonsStateByPeripheral[peripheral.identifier] = 0
    }

    // Review-13 A6: stream teardown stops scanning/connecting
    // and releases anything held.
    @objc func stop() {
        stopped = true
        cancelReconnects()
        centralManager?.stopScan()
        for peripheral in x1Array {
            releaseHeldButtons(for: peripheral)
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        x1Array.removeAll()
        lastButtonsStateByPeripheral.removeAll()
        readbackPending.removeAll() // Review-20 A2
        discoveryRetries.removeAll() // Review-23 L4
        delegate = nil
        centralManager = nil
    }
}

extension X1Mouse: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOff:
            // Review-13 A5: Bluetooth off is a disconnect for
            // every peripheral — release held buttons and tell
            // the delegate, instead of silently dropping the
            // list with buttons stuck down on the host.
            for peripheral in x1Array {
                releaseHeldButtons(for: peripheral)
                delegate?.connectedStateDidChange(identifier: peripheral.identifier,
                                                  isConnected: false)
            }
            x1Array.removeAll()
            lastButtonsStateByPeripheral.removeAll()
            readbackPending.removeAll() // Review-20 A2
            discoveryRetries.removeAll() // Review-23 L4
            cancelReconnects()

        case .poweredOn:
            guard let peripherals = centralManager?.retrieveConnectedPeripherals(withServices: [X1Mouse.X1Service]) else { return }

            for peripheral in peripherals {
                peripheral.delegate = self

                centralManager?.connect(peripheral)

                x1Array.append(peripheral)
            }

            centralManager?.scanForPeripherals(withServices: [X1Mouse.X1Service], options: nil)

        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !x1Array.contains(peripheral) else { return }

        x1Array.append(peripheral)

        peripheral.delegate = self

        centralManager?.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // Review-23 L4: reconnectAttempts is NOT reset here
        // any more — a connect whose discovery then fails
        // reset the backoff every cycle and reconnect-looped
        // at 1 s forever. It resets when a known report
        // characteristic is notify-enabled (discovery
        // actually succeeded).
        reconnectWorkItems[peripheral.identifier]?.cancel()
        reconnectWorkItems[peripheral.identifier] = nil
        delegate?.connectedStateDidChange(identifier: peripheral.identifier, isConnected: true)

        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // Review-12 A-L4 / Review-13 A5: release this
        // peripheral's held buttons and reset its state.
        releaseHeldButtons(for: peripheral)
        readbackPending.removeValue(forKey: peripheral.identifier) // Review-20 A2
        discoveryRetries = discoveryRetries.filter {
            !$0.key.hasPrefix("\(peripheral.identifier)|")
        } // Review-23 L4
        delegate?.connectedStateDidChange(identifier: peripheral.identifier, isConnected: false)

        scheduleReconnect(peripheral) // Review-14 A-F9
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        scheduleReconnect(peripheral) // Review-14 A-F9
    }
}

extension X1Mouse: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        // Review-23 L4: error / missing X1 service retries,
        // then disconnects (see shouldRetryDiscovery).
        let x1Services = (peripheral.services ?? []).filter {
            $0.uuid == X1Mouse.X1Service
        }
        guard error == nil, !x1Services.isEmpty else {
            if shouldRetryDiscovery(peripheral, stage: "services",
                                    object: peripheral) {
                peripheral.discoverServices(nil)
            }
            return
        }
        clearDiscoveryRetries(peripheral, stage: "services",
                              object: peripheral)
        for service in x1Services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        // Review-23 L4: error / no report characteristic
        // retries, then disconnects.
        let characteristics = service.characteristics ?? []
        guard error == nil,
              characteristics.contains(where: {
                  $0.uuid == X1Mouse.characteristicReport
              }) else {
            if shouldRetryDiscovery(peripheral, stage: "characteristics",
                                    object: service) {
                peripheral.discoverCharacteristics(nil, for: service)
            }
            return
        }
        clearDiscoveryRetries(peripheral, stage: "characteristics",
                              object: service)

        for characteristic in characteristics {
            switch characteristic.uuid {
            case X1Mouse.characteristicProtocolMode:
                // select boot mode protocol, allows direct access to mouse
                peripheral.writeValue(Data(bytes: [0], count: 1), for: characteristic, type: CBCharacteristicWriteType.withoutResponse)

            case X1Mouse.characteristicReport:
                peripheral.discoverDescriptors(for: characteristic)

            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        // Review-23 L4: error / no report-reference
        // descriptor retries, then disconnects — without
        // it this characteristic can never be identified
        // or notify-enabled.
        let descriptors = characteristic.descriptors ?? []
        guard error == nil,
              descriptors.contains(where: {
                  $0.uuid == X1Mouse.descriptorReportReference
              }) else {
            if shouldRetryDiscovery(peripheral, stage: "descriptors",
                                    object: characteristic) {
                peripheral.discoverDescriptors(for: characteristic)
            }
            return
        }
        clearDiscoveryRetries(peripheral, stage: "descriptors",
                              object: characteristic)
        for descriptor in descriptors {
            peripheral.readValue(for: descriptor)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        #if swift(>=5.5)
        guard let characteristic = descriptor.characteristic else { return }
        #else
        let characteristic = descriptor.characteristic
        #endif
        guard descriptor.uuid == X1Mouse.descriptorReportReference else { return }
        // Review-23 L4: a failed/malformed report-reference
        // read retries, then disconnects — returning here
        // left the characteristic unidentified forever.
        guard error == nil,
              let value = descriptor.value as? NSData,
              value.count == 2 else { /* report reference is 2 bytes long */
            if shouldRetryDiscovery(peripheral, stage: "descriptorValue",
                                    object: descriptor) {
                peripheral.readValue(for: descriptor)
            }
            return
        }
        clearDiscoveryRetries(peripheral, stage: "descriptorValue",
                              object: descriptor)

        let reportId = (UInt16(value[0]) << 8) | (UInt16(value[1]))

        switch reportId {
        case X1Mouse.xyReport,
             X1Mouse.wheelAndButtonsReport:
            // Review-23 L4: discovery succeeded — the
            // reconnect backoff resets here, not at connect.
            reconnectAttempts[peripheral.identifier] = nil
            peripheral.setNotifyValue(true, for: characteristic)

            if characteristic.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: characteristic)
            }

            // Review-19 A3: reconcile the seeded button state
            // (Review-18) against the mouse's CURRENT state.
            // A button held across a restart swap and released
            // before notify was enabled produces no report at
            // all, so the seed alone never diffs and the gate
            // replays the press forever. Reading the report
            // characteristic once, right after enabling
            // notify, delivers the current buttons through
            // didUpdateValueFor: — released buttons diff
            // against the seed and send mouseUp; still-held
            // buttons diff to nothing (no duplicate press).
            if reportId == X1Mouse.wheelAndButtonsReport,
               characteristic.properties.contains(.read) {
                // Review-20 A2: mark before reading so the
                // delivered report's wheel/xy are suppressed
                // (buttons still diff). CoreBluetooth does
                // not distinguish a read response from a
                // notification in didUpdateValueFor:, so the
                // first wheel/buttons report after this is
                // treated as the read-back; a genuine report
                // racing ahead of it loses one wheel/xy
                // delta, never a button transition.
                readbackPending[peripheral.identifier] = ObjectIdentifier(characteristic)
                peripheral.readValue(for: characteristic)
            }

        default:
            break
        }
    }

    func extendSign(value: UInt16, totalBits: Int) -> Int16 {
        return Int16.init(bitPattern: value << (16 - totalBits)) >> (16 - totalBits)
    }

    func bitState(value: UInt8, forBit bit: UInt8) -> UInt8 {
        guard bit<=7 else { return 0 }

        if value & (1 << bit)==(1 << bit) {
            return 1 << bit
        } else {
            return 0
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        // Review-19 A3: a failed read-back (above) must not
        // parse a stale/nil value as a button report.
        // Review-21 A2: clear the pending flag on error too —
        // left set, the next genuine report was treated as
        // the read-back and its wheel/xy silently suppressed.
        // Review-22 A5: only this characteristic's own
        // failure discharges its read-back.
        let isReadbackCharacteristic =
            readbackPending[peripheral.identifier] == ObjectIdentifier(characteristic)
        guard error == nil else {
            if isReadbackCharacteristic {
                readbackPending.removeValue(forKey: peripheral.identifier)
            }
            return
        }
        guard characteristic.uuid==X1Mouse.characteristicReport else { return }
        guard let descriptors = characteristic.descriptors as [CBDescriptor]? else {
            // Review-21 A2: malformed report structure — the
            // read-back (if this was it) will never parse, so
            // do not leave the flag to eat a genuine report.
            // Review-22 A5: scoped to the read-back
            // characteristic (wheel/buttons only).
            if isReadbackCharacteristic {
                readbackPending.removeValue(forKey: peripheral.identifier)
            }
            return
        }

        for descriptor in descriptors where descriptor.uuid == X1Mouse.descriptorReportReference {
            guard let value = descriptor.value as? NSData, value.count==2 else {
                // Review-22 A5: malformed report-reference
                // descriptor on the read-back characteristic —
                // it will never parse as wheel/buttons, so
                // discharge the flag instead of eating the
                // next genuine report. Other characteristics'
                // malformed descriptors leave it alone.
                if isReadbackCharacteristic {
                    readbackPending.removeValue(forKey: peripheral.identifier)
                }
                continue
            }

            let reportId = (UInt16(value[0]) << 8) | (UInt16(value[1]))

            switch reportId {
            case X1Mouse.xyReport:
                guard let reportData = characteristic.value as NSData? else { continue }
                guard reportData.count == 3 else { continue }

                // unpack the x & y deltas (12 bits each)

                let deltaX: Int16 = extendSign(value: ((UInt16(reportData[0])) | ((UInt16(reportData[1]) & 0xF) << 8)), totalBits: 12)
                let deltaY: Int16 = extendSign(value: ((UInt16(reportData[2]) << 4) | (UInt16(reportData[1]) >> 4)), totalBits: 12)

                delegate?.mouseDidMove(identifier: peripheral.identifier, deltaX: deltaX, deltaY: deltaY)

             case X1Mouse.wheelAndButtonsReport:
                // Review-21 A2: a malformed wheel/buttons
                // report (nil value / wrong length) still
                // discharges the read-back — clear the flag
                // instead of suppressing the next genuine
                // report's wheel/xy.
                guard let reportData = characteristic.value as NSData? else {
                    if isReadbackCharacteristic {
                        readbackPending.removeValue(forKey: peripheral.identifier)
                    }
                    continue
                }

                var wheelByte = reportData.count - 2

                if (reportData.count != 3) && (reportData.count != 5) {
                    if isReadbackCharacteristic {
                        readbackPending.removeValue(forKey: peripheral.identifier)
                    }
                    continue
                }

                // Review-20 A2: read-back report — buttons
                // only; its wheel/xy deltas are stale.
                // Review-22 A5: consumed only by the exact
                // characteristic the read was issued on.
                let isReadback = isReadbackCharacteristic
                if isReadback {
                    readbackPending.removeValue(forKey: peripheral.identifier)
                }

                // newer mice/firmware send xy deltas in this report

                if reportData.count == 5 && !isReadback {
                    let deltaX: Int16 = extendSign(value: ((UInt16(reportData[1])) | ((UInt16(reportData[2]) & 0xF) << 8)), totalBits: 12)
                    let deltaY: Int16 = extendSign(value: ((UInt16(reportData[3]) << 4) | (UInt16(reportData[2]) >> 4)), totalBits: 12)

                    delegate?.mouseDidMove(identifier: peripheral.identifier, deltaX: deltaX, deltaY: deltaY)
                }
                if reportData.count == 5 {
                    wheelByte = reportData.count - 1
                }

                // check to see if any bits in the button state have changed
                // Review-12 A-L4: snapshot the previous state and
                // update it once, after the loop — updating it
                // inside the loop made every simultaneous button
                // after the first compare against the NEW state
                // and vanish.
                let previousButtonsState = lastButtonsStateByPeripheral[peripheral.identifier] ?? 0
                for bit: UInt8 in 0...2 {
                    guard let button = X1MouseButton(rawValue: bit) else { continue }

                    if bitState(value: reportData[0], forBit: bit) == bitState(value: previousButtonsState, forBit: bit) {
                        continue
                    }

                    if bitState(value: reportData[0], forBit: bit) == (1<<bit) {
                        delegate?.mouseDown(identifier: peripheral.identifier, button: button)
                    } else {
                        delegate?.mouseUp(identifier: peripheral.identifier, button: button)
                    }
                }
                lastButtonsStateByPeripheral[peripheral.identifier] = UInt8.init(reportData[0])

                // check whether wheel moved

                if !isReadback && Int8.init(bitPattern: reportData[wheelByte]) != 0 { // Review-20 A2
                    delegate?.wheelDidScroll(identifier: peripheral.identifier, deltaZ: Int8.init(bitPattern: reportData[wheelByte]))
                }

            default:
                break
            }
        }
        // Review-23 L3: empty descriptor list, no
        // report-reference descriptor, or an unknown
        // report id on the read-back characteristic never
        // reached a discharging branch above — the flag
        // stayed set and ate the next genuine report's
        // wheel/xy. Anything still pending for this exact
        // characteristic after the loop is discharged.
        if isReadbackCharacteristic,
           readbackPending[peripheral.identifier]
               == ObjectIdentifier(characteristic) {
            readbackPending.removeValue(forKey: peripheral.identifier)
        }
    }
}
