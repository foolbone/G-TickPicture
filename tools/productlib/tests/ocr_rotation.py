import unittest
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from types import SimpleNamespace
from unittest.mock import patch

from tools import pc_ocr_probe as p


@unittest.skipUnless(p.OCR_AVAILABLE, "OCR dependencies/models unavailable")
class RotationTests(unittest.TestCase):
    def test_clockwise_and_box_mapping(self):
        im = p.np.arange(60 * 100 * 3, dtype=p.np.uint8).reshape(60, 100, 3)
        expected = p.cv2.rotate(im, p.cv2.ROTATE_90_CLOCKWISE)
        self.assertTrue(p.np.array_equal(p.rotate(im, p.cv2.ROTATE_90_CLOCKWISE), expected))
        sess = SimpleNamespace(run=lambda *a: [p.np.zeros((1, 1, 1, 1))])
        boxes = [[[20, 10, 40, 30, .9, 400]], [[20, 70, 40, 90, .9, 400]]]
        with patch.object(p, "det_sess", sess), patch.object(p, "det_input", return_value=(p.np.zeros(1), None)), patch.object(p, "boxes_from_prob_map", side_effect=boxes):
            result = p.det_boxes_multi("", dirs=(1, 2), image=im)
        self.assertEqual([b[:4] for b in result], [[10, 20, 30, 40], [10, 20, 30, 40]])

    def test_supplement_deduplicates_and_preserves_upright(self):
        im = p.np.zeros((60, 100, 3), dtype=p.np.uint8)
        sess = SimpleNamespace(run=lambda *a: [p.np.zeros((1, 1, 1, 1))])
        upright = [[0, 0, 10, 5, .9, 50]]
        extra = [[10, 10, 15, 30, .9], [11, 11, 16, 31, .9], [35, 5, 45, 12, .9]]
        with patch.object(p.np, "fromfile", return_value=p.np.zeros(1)), patch.object(p.cv2, "imdecode", return_value=im), patch.object(p, "det_sess", sess), patch.object(p, "det_input", return_value=(p.np.zeros(1), None)), patch.object(p, "boxes_from_prob_map", return_value=upright), patch.object(p, "det_boxes_multi", return_value=extra), patch.object(p, "recognize", return_value=("test", .9)):
            result = p.run_photo("dummy.jpg", four_dir=True)
        self.assertEqual(result["boxes"], 2)
        self.assertEqual([t["box"] for t in result["texts"]], [[0, 0, 10, 5], [10, 10, 15, 30]])


if __name__ == "__main__":
    unittest.main()
