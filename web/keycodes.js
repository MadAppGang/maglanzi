// Key codes match the verified HID Keyboard usages and vibekey.py.
const key = (code, label, category = "basic", aliases = "") => ({
  code,
  label,
  category,
  aliases,
});
export const KEYCODES = [
  key(0x00, "No key", "special", "none disabled"),
  key(0x01, "Mac Fn", "modifier", "function globe custom ErrorRollOver factory unconfigured"),
  ...Array.from({ length: 26 }, (_, i) =>
    key(4 + i, String.fromCharCode(65 + i)),
  ),
  ...Array.from({ length: 10 }, (_, i) => key(0x1e + i, String((i + 1) % 10))),
  key(0x28, "Enter", "basic", "return"),
  key(0x29, "Esc", "basic", "escape"),
  key(0x2a, "Backspace", "basic", "backspace delete"),
  key(0x2b, "Tab", "basic", "tab"),
  key(0x2c, "Space", "basic", "space spacebar"),
  ...["−", "=", "[", "]", "\\", "#", ";", "'", "`", ",", ".", "/"].map(
    (label, i) => key(0x2d + i, label),
  ),
  key(0x39, "Caps Lock", "basic", "capslock"),
  ...Array.from({ length: 12 }, (_, i) =>
    key(0x3a + i, `F${i + 1}`, "function"),
  ),
  ...Array.from({ length: 12 }, (_, i) =>
    key(0x68 + i, `F${i + 13}`, "function"),
  ),
  ...[
    "Print Screen",
    "Scroll Lock",
    "Pause",
    "Insert",
    "Home",
    "Page Up",
    "Delete",
    "End",
    "Page Down",
    "→",
    "←",
    "↓",
    "↑",
  ].map((label, i) =>
    key(
      0x46 + i,
      label,
      "navigation",
      [
        "screenshot printscreen",
        "scrolllock",
        "pause break",
        "insert",
        "home",
        "page up pageup",
        "delete forward",
        "end",
        "page down pagedown",
        "right arrow",
        "left arrow",
        "down arrow",
        "up arrow",
      ][i],
    ),
  ),
  ...[
    "Num Lock",
    "Num /",
    "Num *",
    "Num −",
    "Num +",
    "Num Enter",
    "Num 1",
    "Num 2",
    "Num 3",
    "Num 4",
    "Num 5",
    "Num 6",
    "Num 7",
    "Num 8",
    "Num 9",
    "Num 0",
    "Num .",
  ].map((label, i) => key(0x53 + i, label, "numpad", "numpad keypad")),
  key(0x65, "Menu", "special", "menu application"),
  ...[
    "L Ctrl",
    "L Shift",
    "L Option",
    "L Command",
    "R Ctrl",
    "R Shift",
    "R Option",
    "R Command",
  ].map((label, i) =>
    key(0xe0 + i, label, "modifier", "modifier ctrl shift alt cmd"),
  ),
];
export const CATEGORIES = [
  ["basic", "Basic"],
  ["function", "Function"],
  ["navigation", "Navigation"],
  ["modifier", "Modifiers"],
  ["numpad", "Numpad"],
  ["special", "Other"],
];
export const DEFAULT_CODES = [1, 0x28, 0x29, 0x46, 0x4f, 0x2a];
export const CONTROLS = [
  "Key 1 · top",
  "Key 2 · middle",
  "Key 3 · bottom",
  "Knob · press",
  "Knob · twist right",
  "Knob · twist left",
];
export const labelFor = (code) =>
  KEYCODES.find((k) => k.code === code)?.label ??
  (code == null ? "Custom mapping" : `0x${code.toString(16).toUpperCase()}`);
export const hex = (code) =>
  code == null ? "—" : `0x${code.toString(16).toUpperCase().padStart(2, "0")}`;
export const validCode = (code) =>
  Number.isInteger(code) && KEYCODES.some((k) => k.code === code);

export function parseProfile(value) {
  if (
    !value ||
    value.version !== 1 ||
    value.device !== "AU05" ||
    !Array.isArray(value.keys) ||
    value.keys.length !== 6
  ) {
    throw new Error("This is not a valid AU05 profile (version 1 with six controls is required).");
  }
  const seen = new Set();
  for (const entry of value.keys) {
    if (
      !entry ||
      !Number.isInteger(entry.index) ||
      entry.index < 0 ||
      entry.index > 5 ||
      seen.has(entry.index) ||
      !validCode(entry.code)
    ) {
      throw new Error("The profile has duplicate controls or unsupported key codes; nothing was imported.");
    }
    seen.add(entry.index);
  }
  return value.keys
    .slice()
    .sort((a, b) => a.index - b.index)
    .map((k) => k.code);
}
