"""pytest 公共配置：把 server 目录加进 import 路径。"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
