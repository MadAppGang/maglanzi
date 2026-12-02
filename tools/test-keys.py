#!/usr/bin/env python3
"""Keeps provider API keys for tests and benches in one local file, outside the repository.

The file is ~/.config/molanzi/test-keys.env (or $MOLANZI_TEST_KEYS), readable only by its owner,
one PROVIDER=key line per provider. Provider names are the app's: openAI, anthropic, google, ...

  python3 tools/test-keys.py import           copy every key the app has saved in the Keychain
  python3 tools/test-keys.py set anthropic    type or paste a key; nothing is echoed
  python3 tools/test-keys.py remove google    forget one key
  python3 tools/test-keys.py status           which providers have a key; never prints a key
  python3 tools/test-keys.py path             where the file is

macOS asks once per key before `import` may read it; choose Allow.
Programs read the file with load() below, or tools/test-keys.py's format: KEY=VALUE, # comments.
"""
import getpass
import os
import pathlib
import subprocess
import sys

PROVIDERS = ["openAI", "groq", "google", "deepgram", "elevenLabs", "mistral", "anthropic", "openRouter"]
SERVICE = "com.madappgang.molanzi.voice"


def path():
    return pathlib.Path(os.environ.get("MOLANZI_TEST_KEYS") or "~/.config/molanzi/test-keys.env").expanduser()


def load():
    """Provider name to key. A missing file is an empty set of keys."""
    keys = {}
    file = path()
    if not file.exists():
        return keys
    for line in file.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            name, value = line.split("=", 1)
            keys[name.strip()] = value.strip()
    return keys


def save(keys):
    file = path()
    file.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(file.parent, 0o700)
    text = "# Provider API keys for Molanzi tests and benches. Keep this file private.\n"
    text += "".join("%s=%s\n" % (name, keys[name]) for name in sorted(keys))
    descriptor = os.open(file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        handle.write(text)
    os.chmod(file, 0o600)


def keychain(provider):
    result = subprocess.run(["security", "find-generic-password", "-s", SERVICE, "-a", provider, "-w"],
                            capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else None


def provider_name(argument):
    for name in PROVIDERS:
        if name.lower() == argument.lower():
            return name
    sys.exit("Unknown provider %r. Choose one of: %s" % (argument, ", ".join(PROVIDERS)))


def main(arguments):
    command = arguments[0] if arguments else "status"
    keys = load()
    if command == "import":
        found = []
        for name in PROVIDERS:
            value = keychain(name)
            if value:
                keys[name] = value
                found.append(name)
        save(keys)
        print("Copied from the Keychain: %s" % (", ".join(found) or "none"))
    elif command == "set" and len(arguments) == 2:
        name = provider_name(arguments[1])
        value = getpass.getpass("%s key (hidden): " % name).strip()
        if not value:
            sys.exit("No key entered; nothing changed.")
        keys[name] = value
        save(keys)
        print("Saved the %s key." % name)
    elif command == "remove" and len(arguments) == 2:
        name = provider_name(arguments[1])
        keys.pop(name, None)
        save(keys)
        print("Removed the %s key." % name)
    elif command == "path":
        print(path())
    elif command == "status":
        print(path())
        for name in PROVIDERS:
            print("  %-11s %s" % (name, "set" if keys.get(name) else "-"))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
