"""Compatibility entry point for the retained v2 native control suite.
The removed campaign/v1 pressure runner is superseded by run_control_v2.py.
"""
from pathlib import Path
import runpy
runpy.run_path(str(Path(__file__).with_name('run_control_v2.py')), run_name='__main__')
