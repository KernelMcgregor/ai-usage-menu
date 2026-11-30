"""Cut the app's own 2x UI captures into the kit's shots/ folder.
Refresh the captures first: TEST_RUNNER_RECORD_SITE=1 ./app/build.sh test (writes handoff/screenshots/)."""
from pathlib import Path
from PIL import Image

repo = Path(__file__).resolve().parents[2]
src = repo / 'handoff/screenshots'
out = Path(__file__).resolve().parent / 'shots'
out.mkdir(exist_ok=True)
for t in ('dark', 'light'):
    normal = Image.open(src / f'site-retina/normal-{t}@2x.png').convert('RGB')
    normal.save(out / f'panel-{t}.png')
    normal.crop((0, 0, 760, 640)).save(out / f'claude-{t}.png')
    Image.open(src / f'site-retina/codex-plan-{t}@2x.png').convert('RGB').crop((0, 0, 760, 710)).save(out / f'codex-{t}.png')
    Image.open(src / f'site-retina/breakdown-{t}@2x.png').convert('RGB').crop((0, 820, 760, 1580)).save(out / f'contrib-{t}.png')
    # Full panels for the menu bar shots (menubar.swift): Codex, and the breakdown down to its last tip.
    # The real popover fits its content, so drop the test's empty space and keep the footer (from y 1003).
    footer = normal.crop((0, 1003, 760, 1070))
    def fitted(image, end, name):
        panel = Image.new('RGB', (760, end + 40 + footer.height), image.getpixel((380, end + 10)))
        panel.paste(image.crop((0, 0, 760, end)), (0, 0)); panel.paste(footer, (0, end + 40)); panel.save(out / name)
    fitted(Image.open(src / f'site-retina/codex-plan-{t}@2x.png').convert('RGB'), 700, f'codex-full-{t}.png')
    fitted(Image.open(src / f'site-retina/breakdown-{t}@2x.png').convert('RGB'), 1640, f'breakdown-tall-{t}.png')
for name in ('usage-30', 'usage-72', 'usage-94', 'two-numbers-dark', 'two-numbers-light', 'light-37'):
    Image.open(src / f'dock/{name}-1024.png').save(out / f'dock-{name}.png')
print('shots ready:', len(list(out.glob('*.png'))))
