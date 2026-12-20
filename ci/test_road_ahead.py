#!/usr/bin/env python3
"""前方車路幾何合成測試（鏡像 RoadAhead.evaluate）。"""
import math, unittest

def to_user(e, n, heading):
    h = math.radians(heading)
    return (e*math.cos(h)-n*math.sin(h), e*math.sin(h)+n*math.cos(h))

def evaluate(ways, heading=0.0):
    out, nearest = [], None
    for enu, width in ways:
        for (e1,n1),(e2,n2) in zip(enu, enu[1:]):
            a, b = to_user(e1,n1,heading), to_user(e2,n2,heading)
            dx, dy = b[0]-a[0], b[1]-a[1]
            length = math.hypot(dx,dy)
            if length <= 0.01: continue
            angle = math.degrees(math.atan2(abs(dx),abs(dy)))
            half = width/2
            nx, ny = -dy/length*half, dx/length*half
            poly = [(a[0]+nx,a[1]+ny),(b[0]+nx,b[1]+ny),
                    (b[0]-nx,b[1]-ny),(a[0]-nx,a[1]-ny)]
            lats=[p[0] for p in poly]; fwds=[p[1] for p in poly]
            if min(lats)>0.9 or max(lats)<-0.9: continue
            if max(fwds)<0 or min(fwds)>10.5: continue
            if angle < 35: continue
            if angle < 55 and not (min(lats)<-0.9 and max(lats)>0.9):
                continue
            near=max(0.0,min(fwds))
            nearest=near if nearest is None else min(nearest,near)
            out.append(poly)
    return out, nearest

class RoadAhead(unittest.TestCase):
    def test_cross_road_ahead(self):
        # 橫向車路中心線在前方8m，路寬6 -> 近緣5m
        segs, near = evaluate([([(-20,8),(20,8)],6)])
        self.assertTrue(segs); self.assertAlmostEqual(near,5.0,places=6)
    def test_parallel_no_trigger(self):
        segs, near = evaluate([([(2,-5),(2,20)],6)])
        self.assertEqual(segs,[]); self.assertIsNone(near)
    def test_no_road(self):
        self.assertEqual(evaluate([]),([],None))
    def test_far_road_no_trigger(self):
        segs,_=evaluate([([(-20,20),(20,20)],6)])
        self.assertEqual(segs,[])
    def test_heading_rotation(self):
        # 朝東(90°)時，東邊橫路變前方
        segs,near=evaluate([([(8,-20),(8,20)],6)],heading=90)
        self.assertTrue(segs); self.assertAlmostEqual(near,5.0,places=6)
        # 朝北時同一條路是平行側路，不觸發
        segs2,_=evaluate([([(8,-20),(8,20)],6)],heading=0)
        self.assertEqual(segs2,[])
    def test_diagonal_crossing(self):
        segs,_=evaluate([([(-10,2),(10,12)],6)])
        self.assertTrue(segs)
    def test_behind_no_trigger(self):
        segs,_=evaluate([([(-20,-8),(20,-8)],6)])
        self.assertEqual(segs,[])

if __name__=="__main__":
    unittest.main(verbosity=2)
