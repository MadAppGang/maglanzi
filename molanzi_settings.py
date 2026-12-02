"""Stores local feature switches, separate from the on-device key mapping."""
from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile


class LocalSettings:
    def __init__(self, path=None, persistent=True):
        self.path = Path(path) if path else Path.home() / 'Library/Application Support/Molanzi/settings.json'
        self.persistent = persistent
        self.fn_enabled = False
        self.error = None
        if persistent and self.path.exists():
            try:
                value = json.loads(self.path.read_text(encoding='utf-8'))
                if (not isinstance(value, dict) or value.get('version') != 1
                        or type(value.get('fnEnabled')) is not bool):
                    raise ValueError('Unsupported settings format')
                self.fn_enabled = value['fnEnabled']
            except (OSError, ValueError) as exc:
                self.error = f'Cannot read local settings; Fn conversion stays disabled: {exc}'

    def save_fn(self, enabled):
        if type(enabled) is not bool:
            raise ValueError('The Fn switch must be a boolean')
        if self.persistent:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            temporary = None
            try:
                with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8',
                                                 dir=self.path.parent, prefix='.settings-',
                                                 delete=False) as stream:
                    temporary = Path(stream.name)
                    os.chmod(temporary, 0o600)
                    json.dump({'version': 1, 'fnEnabled': enabled}, stream)
                    stream.write('\n')
                    stream.flush()
                    os.fsync(stream.fileno())
                os.replace(temporary, self.path)
            finally:
                if temporary and temporary.exists():
                    temporary.unlink()
        self.fn_enabled = enabled
        self.error = None
