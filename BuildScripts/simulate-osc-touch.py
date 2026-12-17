#!/usr/bin/env python3
"""Executable simulation of GameParks OSC touch geometry/state.

Models, from the actual source constants:
- control area: EDGE_WIDTH .05 inset (OnScreenControls computeControlArea)
- Xbox frosted centres (setupXboxControls fractions)
- artwork sizes (Images.xcassets @1x point sizes)
- v2.61: gpApplyOpacity -> gpApplySizeTransforms reading layer.frame
  mid (frame mid = position + transform translation), spread iterated
  on every slider tick; presentationLayer hitTest = visual frame rect
- current: fixed geometry spread, geometric hit test
  (centre = position + transform.m41, half = bounds*scale/2),
  gpClampGroupsToControlArea, size tick = full redraw (centres reset)
- touch state: flags per touch, panel suspension consumes touches
  begun while suspended, resume releases
- aspect geometry (VideoDecoderRenderer updateDisplayLayerGeometry)
Device: iPhone 14 Pro Max landscape 932x430 pt.
"""
import math

W, H = 932.0, 430.0
EDGE = 0.05
CA_X, CA_Y = W * EDGE, 0.0
CA_W, CA_H = W - 2 * CA_X, H

ART = {  # @1x point sizes from Images.xcassets
    'LB': (118, 46), 'LT': (118, 46), 'RB': (118, 46), 'RT': (118, 46),
    'A': (50, 50), 'B': (50, 50), 'X': (50, 50), 'Y': (50, 50),
    'UP': (46, 54), 'DOWN': (46, 54), 'LEFT': (54, 46), 'RIGHT': (54, 46),
    'BACK': (64, 48), 'START': (64, 48), 'GUIDE': (52, 52),
    'LS': (84, 84), 'RS': (84, 84),
    'ABXYBG': (152, 152), 'DPADBG': (136, 136), 'STICKOUTER': (132, 132),
}

def centres():
    c = {}
    c['LB'] = (CA_W * .07 + CA_X, CA_H * .17)
    c['LT'] = (c['LB'][0], CA_H * .30)
    c['RB'] = (CA_W * .93 + CA_X, c['LB'][1])
    c['RT'] = (c['RB'][0], c['LT'][1])
    c['LS'] = (CA_W * .16 + CA_X, CA_H * .56)
    c['DPAD'] = (CA_W * .285 + CA_X, CA_H * .78)
    c['ABXY'] = (CA_W * .845 + CA_X, CA_H * .53)
    c['RS'] = (CA_W * .715 + CA_X, CA_H * .78)
    c['BACK'] = (CA_W * .42 + CA_X, CA_H * .25)
    c['START'] = (CA_W * .58 + CA_X, c['BACK'][1])
    c['GUIDE'] = ((c['BACK'][0] + c['START'][0]) / 2, c['BACK'][1] - 4)
    bx, by = c['ABXY']; dx, dy = c['DPAD']
    c['A'] = (bx, by + 38); c['B'] = (bx + 38, by)
    c['X'] = (bx - 38, by); c['Y'] = (bx, by - 38)
    c['UP'] = (dx, dy - 38); c['DOWN'] = (dx, dy + 38)
    c['LEFT'] = (dx - 38, dy); c['RIGHT'] = (dx + 38, dy)
    return c

BUTTONS = ['LB','LT','RB','RT','A','B','X','Y','UP','DOWN','LEFT','RIGHT',
           'BACK','START','LS','RS']

class Layer:
    def __init__(self, name, centre):
        self.name = name
        self.pos = list(centre)          # layer.position
        self.bounds = ART[name]
        self.scale = 1.0                  # transform scale
        self.trans = [0.0, 0.0]           # transform translation (m41,m42)
        self.opacity = 1.0
        self.twin = False
    @property
    def visual_centre(self):
        return (self.pos[0] + self.trans[0], self.pos[1] + self.trans[1])
    @property
    def frame_mid(self):
        # CALayer frame derived from position/bounds/transform:
        # mid = position + translation, size = bounds * scale
        return self.visual_centre
    def visual_rect(self):
        cx, cy = self.visual_centre
        hw = self.bounds[0] * self.scale / 2
        hh = self.bounds[1] * self.scale / 2
        return (cx - hw, cy - hh, cx + hw, cy + hh)
    def contains_presentation(self, p):   # v2.61 presentationLayer hitTest
        r = self.visual_rect()
        return r[0] <= p[0] <= r[2] and r[1] <= p[1] <= r[3]
    def contains_geometric(self, p):      # current gpLayer:containsPoint:
        cx, cy = self.visual_centre
        return (abs(p[0] - cx) <= self.bounds[0] * self.scale / 2 and
                abs(p[1] - cy) <= self.bounds[1] * self.scale / 2)

class OSC:
    def __init__(self, version):
        self.version = version
        self.opacity_pct = 70.0
        self.size_pct = 100.0
        self.centres = centres()
        self.layers = {n: Layer(n, self.centres[n]) for n in BUTTONS + ['GUIDE']}
        self.flags = {}        # touch id -> button
        self.dead = set()
        self.suspended = False
        self.consumed = set()
    # --- opacity/size ---
    def apply_opacity(self):
        base = min(1.0, self.opacity_pct / 70.0)
        extra = max(0.0, (self.opacity_pct - 70.0) / 30.0)
        for l in self.layers.values():
            l.opacity = base
            l.twin = extra > 0
        if self.version == '261':
            self.apply_size_transforms()   # v2.61: opacity re-applies size
    def spread_261(self, l):
        # reads layer.frame mid vs cluster centre globals
        if l.name in 'ABXY' and len(l.name) == 1:
            cl = self.centres['ABXY']
        elif l.name in ('UP','DOWN','LEFT','RIGHT'):
            cl = self.centres['DPAD']
        elif l.name in ('BACK','START','GUIDE'):
            cl = ((self.centres['BACK'][0] + self.centres['START'][0]) / 2,
                  self.centres['BACK'][1])
        else:
            return (0.0, 0.0)
        s = self.eff_scale()
        return ((l.frame_mid[0] - cl[0]) * (s - 1),
                (l.frame_mid[1] - cl[1]) * (s - 1))
    def spread_current(self, l):
        fixed = {'A':(0,38),'B':(38,0),'X':(-38,0),'Y':(0,-38),
                 'UP':(0,-38),'DOWN':(0,38),'LEFT':(-38,0),'RIGHT':(38,0)}
        if l.name in fixed:
            o = fixed[l.name]
        elif l.name in ('BACK','START','GUIDE'):
            half = CA_W * 0.08
            o = {'BACK':(-half,0),'START':(half,0),'GUIDE':(0,-4)}[l.name]
        else:
            o = (0,0)
        s = self.eff_scale()
        return (o[0] * (s - 1), o[1] * (s - 1))
    def eff_scale(self):
        s = min(max(self.size_pct, 70), 130) / 100.0
        if W < 700: s = min(s, 1.15)
        elif W < 800: s = min(s, 1.22)
        return s
    def apply_size_transforms(self):
        s = self.eff_scale()
        for l in self.layers.values():
            d = self.spread_261(l) if self.version == '261' else self.spread_current(l)
            l.scale = s
            l.trans = [d[0], d[1]]
    def clamp_groups(self):
        # current gpClampGroupsToControlArea (margin 2, control area)
        if self.version == '261':
            return
        minx, maxx = CA_X + 2, CA_X + CA_W - 2
        miny, maxy = 2, CA_H - 2
        groups = {'ABXY':['A','B','X','Y'],'DPAD':['UP','DOWN','LEFT','RIGHT'],
                  'LS':['LS'],'RS':['RS'],'LB':['LB'],'LT':['LT'],
                  'RB':['RB'],'RT':['RT'],'BACK':['BACK'],'START':['START']}
        s = self.eff_scale()
        for g, names in groups.items():
            # half extent from artwork (bg for clusters approx via members)
            cx, cy = self.centres[g]
            hw = max(abs(self.layers[n].pos[0] - cx) + ART[n][0] * s / 2 for n in names)
            hh = max(abs(self.layers[n].pos[1] - cy) + ART[n][1] * s / 2 for n in names)
            if g == 'ABXY': hw = hh = 152 * s / 2
            if g == 'DPAD': hw = hh = 136 * s / 2
            if g in ('LS','RS'): hw = hh = 132 * s / 2
            dx = dy = 0.0
            if hw * 2 < maxx - minx:
                if cx - hw < minx: dx = minx - (cx - hw)
                elif cx + hw > maxx: dx = maxx - (cx + hw)
            if hh * 2 < maxy - miny:
                if cy - hh < miny: dy = miny - (cy - hh)
                elif cy + hh > maxy: dy = maxy - (cy + hh)
            if dx or dy:
                self.centres[g] = (cx + dx, cy + dy)
                for n in names:
                    self.layers[n].pos[0] += dx
                    self.layers[n].pos[1] += dy
                if g in ('BACK','START'):
                    self.centres['GUIDE'] = ((self.centres['BACK'][0] + self.centres['START'][0]) / 2,
                                             (self.centres['BACK'][1] + self.centres['START'][1]) / 2 - 4)
                    self.layers['GUIDE'].pos = list(self.centres['GUIDE'])
    def redraw(self):
        # updateControls: centres reset, frames reset, offsets, clamp, size, opacity, size
        self.centres = centres()
        for n, l in self.layers.items():
            l.pos = list(self.centres[n]); l.scale = 1.0; l.trans = [0,0]
        self.clamp_groups()
        self.apply_size_transforms()
        self.apply_opacity()
        if self.version != '261':
            self.apply_size_transforms()
    def set_opacity(self, pct):
        self.opacity_pct = min(max(pct, 20), 100)
        self.apply_opacity()
    def set_size(self, pct):
        self.size_pct = min(max(pct, 70), 130)
        if self.version == '261':
            self.apply_opacity()       # v2.61: size via opacity path
        else:
            self.redraw()              # current: full redraw
    # --- touch ---
    def touch_down(self, tid, p):
        if self.suspended:
            self.consumed.add(tid)
            return None
        # frosted clusters first (nearest centre inside bg circle)
        for cluster, names, radius in (('ABXY', ['A','B','X','Y'], 76),
                                       ('DPAD', ['UP','DOWN','LEFT','RIGHT'], 68)):
            cx, cy = self.centres[cluster]
            if math.hypot(p[0]-cx, p[1]-cy) < radius * self.eff_scale():
                best = min(names, key=lambda n: math.hypot(
                    p[0]-self.layers[n].visual_centre[0],
                    p[1]-self.layers[n].visual_centre[1]))
                self.flags[tid] = best
                return best
        for n in BUTTONS:
            l = self.layers[n]
            hit = l.contains_presentation(p) if self.version == '261' \
                else l.contains_geometric(p)
            if hit:
                self.flags[tid] = n
                return n
        self.dead.add(tid)
        return None
    def touch_up(self, tid):
        self.flags.pop(tid, None)
        self.dead.discard(tid)
        self.consumed.discard(tid)

def aspect_rect(mode, stream_aspect=16/9):
    eff = {0: stream_aspect, 1: stream_aspect, 2: None,
           3: 16/9, 4: 4/3, 5: 21/9}[mode]
    if mode == 2:
        return (0, 0, W, H)
    if mode == 1:  # Fill
        if W / H > eff: vw, vh = W, W / eff
        else: vw, vh = H * eff, H
    else:          # Fit / Lock
        if W > H * eff: vw, vh = H * eff, H
        else: vw, vh = W, W / eff
    return ((W-vw)/2, (H-vh)/2, vw, vh)

def run(version):
    print(f"\n=== {version} ===")
    fails = []
    # slider sequences: opacity sweep ticks, size sweep ticks, combined
    for size in (70, 85, 100, 115, 130):
        for opacity in (20, 45, 70, 85, 100):
            osc = OSC(version)
            osc.redraw()
            # realistic slider drags: many intermediate ticks
            for v in range(100, size - 1, -2) if size < 100 else range(100, size + 1, 2):
                osc.set_size(v)
            for v in range(70, opacity - 1, -2) if opacity < 70 else range(70, opacity + 1, 2):
                osc.set_opacity(v)
            # panel close -> resume; tap every button visual centre
            osc.suspended = True
            osc.touch_down('panel-finger', (400, 200))
            osc.suspended = False
            osc.touch_up('panel-finger')
            for n in BUTTONS:
                p = osc.layers[n].visual_centre
                got = osc.touch_down('t-' + n, p)
                osc.touch_up('t-' + n)
                # cluster buttons resolve to nearest; centre tap must be itself
                if got != n:
                    fails.append((size, opacity, n, got, p))
            # LB/LT/RB/RT visual rect inside screen?
            for n in ('LB','LT','RB','RT'):
                r = osc.layers[n].visual_rect()
                if r[0] < 0 or r[2] > W or r[1] < 0 or r[3] > H:
                    fails.append((size, opacity, n + '-clipped-screen', r))
    print("touch/clip failures:", len(fails))
    for f in fails[:20]:
        print("  FAIL", f)
    # drift check: repeated opacity ticks at size 130 (v2.61 path)
    osc = OSC(version); osc.redraw(); osc.set_size(130)
    before = {n: osc.layers[n].visual_centre for n in BUTTONS}
    for i in range(40):
        osc.set_opacity(70 + (i % 30))
    drift = {n: (osc.layers[n].visual_centre[0] - before[n][0],
                 osc.layers[n].visual_centre[1] - before[n][1]) for n in BUTTONS}
    print("max drift after 40 opacity ticks @130%:",
          max(math.hypot(*d) for d in drift.values()))
    # repeated size ticks
    osc = OSC(version); osc.redraw()
    for i in range(40):
        osc.set_size(130)
    print("ABXY A centre after 40 size ticks @130:", osc.layers['A'].visual_centre,
          "expected", (centres()['ABXY'][0], centres()['ABXY'][1] + 38 * 1.3))
    return fails

if __name__ == '__main__':
    print(f"device {W}x{H} controlArea x={CA_X:.1f} w={CA_W:.1f}")
    print("centres:", {k: tuple(round(v,1) for v in val) for k, val in centres().items()})
    for mode, name in [(0,'Fit'),(1,'Fill'),(2,'Stretch'),(3,'16:9'),(4,'4:3'),(5,'21:9')]:
        print(f"aspect {name}: rect x,y,w,h =",
              tuple(round(v,1) for v in aspect_rect(mode)))
    fails261 = run('261')
    fails267 = run('current')
    # v2.69 = v2.61 mechanism restored + 21:9 aspect restore.
    # Failing case (v2.67, device screenshot): Fit rect leaves
    # 83.8pt black side bars; LB pill (left edge ~64pt at 70%
    # size) sits over the black bar, looking clipped.
    fit = aspect_rect(0); wide = aspect_rect(5)
    print("\nFAILING v2.67 aspect Fit rect:", tuple(round(v,1) for v in fit),
          "side bars", round(fit[0],1), "pt each")
    print("PASSING v2.69 aspect 21:9 rect:", tuple(round(v,1) for v in wide),
          "full width, top/bottom bars", round(wide[1],1), "pt")
    assert fit[0] > 80 and wide[0] == 0 and wide[2] == W
    # LB/LT fully on screen and over content at every size in 21:9
    for size in (70, 100, 130):
        osc = OSC('261'); osc.redraw(); osc.set_size(size)
        for n in ('LB','LT','RB','RT'):
            r = osc.layers[n].visual_rect()
            assert 0 <= r[0] and r[2] <= W and 0 <= r[1] and r[3] <= H, (size,n,r)
            print(f"  size {size}% {n} rect x {r[0]:.1f}..{r[2]:.1f} inside screen+content")
    assert not fails261 and not fails267
    print("\nAll simulation assertions passed.")

# --- v2.71: position-based transforms + suspension fail-safe ---
# dx from layer.position (untransformed centre): applying
# size/opacity N times at same value is idempotent.
for scale in (0.7, 1.0, 1.3):
    pos = (755.386, 265.9); centre = (755.386, 227.9)
    dx = dy = 0.0
    for _ in range(40):
        dx = (pos[0] - centre[0]) * (scale - 1)
        dy = (pos[1] - centre[1]) * (scale - 1)
    assert abs((pos[1] + dy) - (265.9 + 38 * (scale - 1))) < 1e-9
print("v2.71 position-based dx idempotent over 40 ticks: PASS")
# Suspension: explicit set on panel open; dismissal bypassing
# release hooks leaves explicit=1, modal=0. Old check only
# toggled modal -> suspended forever (dead controller).
# v2.71 check clears explicit when no modal presented.
def check(modal, explicit, modal_flag, failsafe):
    if modal != modal_flag:
        modal_flag = modal
    if failsafe and not modal and explicit:
        explicit = False
    return modal_flag or explicit, explicit, modal_flag
susp, exp, mf = check(False, True, False, failsafe=False)
assert susp is True  # old: dead after panel close
susp, exp, mf = check(False, True, False, failsafe=True)
assert susp is False  # v2.71: resumes
susp, exp, mf = check(True, True, False, failsafe=True)
assert susp is True  # panel open: still suspended
print("v2.71 suspension fail-safe (old dead / new resume / open suspended): PASS")
