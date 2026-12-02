"""Compatibility import for the shared SBG linework implementation."""
import sys
from pathlib import Path
_parent=str(Path(__file__).resolve().parent.parent)
if _parent not in sys.path:sys.path.append(_parent)
from shared_linework import raster_survey_vectors as _shared
sys.modules[__name__]=_shared
if __name__=='__main__':
    import json
    _shared.worker(json.load(sys.stdin))
