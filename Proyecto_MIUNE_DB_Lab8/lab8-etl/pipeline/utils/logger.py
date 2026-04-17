"""
pipeline/utils/logger.py
Logger centralizado con salida coloreada en consola y archivo rotativo.
"""
from __future__ import annotations

import logging
import sys
from datetime import datetime
from pathlib import Path

try:
    import colorlog
    _HAS_COLOR = True
except ImportError:
    _HAS_COLOR = False


def get_logger(name: str, log_dir: Path | None = None, level: str = "INFO") -> logging.Logger:
    """
    Retorna un logger configurado con:
    - Consola con colores (si colorlog está instalado)
    - Archivo diario en log_dir/{name}_{YYYYMMDD}.log
    """
    logger = logging.getLogger(name)
    if logger.handlers:
        return logger   # Ya configurado

    logger.setLevel(getattr(logging, level.upper(), logging.INFO))

    fmt_str = "%(asctime)s [%(levelname)-8s] %(name)s — %(message)s"
    date_fmt = "%Y-%m-%d %H:%M:%S"

    # ── Consola ───────────────────────────────────────────────
    if _HAS_COLOR:
        color_fmt = (
            "%(log_color)s%(asctime)s [%(levelname)-8s]%(reset)s "
            "%(cyan)s%(name)s%(reset)s — %(message)s"
        )
        console_handler = colorlog.StreamHandler(sys.stdout)
        console_handler.setFormatter(colorlog.ColoredFormatter(
            color_fmt,
            datefmt=date_fmt,
            log_colors={
                "DEBUG":    "white",
                "INFO":     "green",
                "WARNING":  "yellow",
                "ERROR":    "red",
                "CRITICAL": "bold_red",
            }
        ))
    else:
        console_handler = logging.StreamHandler(sys.stdout)
        console_handler.setFormatter(logging.Formatter(fmt_str, datefmt=date_fmt))

    logger.addHandler(console_handler)

    # ── Archivo ───────────────────────────────────────────────
    if log_dir:
        log_dir = Path(log_dir)
        log_dir.mkdir(parents=True, exist_ok=True)
        log_file = log_dir / f"{name}_{datetime.now().strftime('%Y%m%d')}.log"
        file_handler = logging.FileHandler(log_file, encoding="utf-8")
        file_handler.setFormatter(logging.Formatter(fmt_str, datefmt=date_fmt))
        logger.addHandler(file_handler)

    return logger
