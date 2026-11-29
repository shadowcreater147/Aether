from pathlib import Path

path = Path("packages/AetherSystem4/src/parts/activity.c")
text = path.read_text(encoding="utf-8")
old = 'struct ex_value *layout = block(ex, "アクティビティ");'
new = 'struct ex_value *layout = block2(ex, "アクティビティ", "活动");'
if old not in text and new not in text:
    raise SystemExit("Expected layout lookup not found")
if old in text:
    text = text.replace(old, new, 1)
    path.write_text(text, encoding="utf-8")
print("Rance03 layout alias applied")
