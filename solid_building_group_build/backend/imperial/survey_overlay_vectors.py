"""Compatibility import for the shared SBG linework implementation."""
import sys
from pathlib import Path
_parent=str(Path(__file__).resolve().parent.parent)
if _parent not in sys.path:sys.path.append(_parent)
from shared_linework import survey_overlay_vectors as _shared
sys.modules[__name__]=_shared
