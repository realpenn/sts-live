import unittest

import numpy as np

from model_lab.reference import yamnet_route_score


class YAMNetProjectionTests(unittest.TestCase):
    def test_projects_official_vocal_music_ontology_into_singing_evidence(self) -> None:
        values = np.zeros(521, dtype=np.float32)
        values[0] = 0.7
        values[24] = 0.2
        values[27] = 0.6
        values[28] = 0.55
        values[32] = 0.4
        values[132] = 0.8
        values[266] = 0.75

        self.assertEqual(yamnet_route_score(values), {
            "speech": float(values[0]),
            "singing": float(values[266]),
            "humming": float(values[32]),
            "music": float(values[132]),
        })


if __name__ == "__main__":
    unittest.main()
