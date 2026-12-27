#!/bin/zsh
# Usage: ./reocr.sh <book folder>
exec "${0:A:h}/.venv/bin/python" "${0:A:h}/reocr.py" "$@"
