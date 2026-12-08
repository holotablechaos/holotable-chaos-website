"""Copy the allowlisted site (without MP3s) into a test folder. Usage: python3 copy_site.py DEST"""
import shutil
import sys
from pathlib import Path

repo = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(repo / "scripts"))
import stage_pages  # noqa: E402

dest = Path(sys.argv[1])
plan = stage_pages.make_plan(repo, repo / "_site")
for relative in plan.files:
    if relative.lower().endswith(".mp3"):
        continue
    target = dest / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(repo / relative, target)
print(f"Copied {sum(1 for f in plan.files if not f.lower().endswith('.mp3'))} files to {dest}")
