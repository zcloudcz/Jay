#!/usr/bin/env python3
"""Static checks for the presentation site (run: python3 site/check.py).

Fails on a broken internal link or anchor, a missing image, WebP over the size
budget, an external resource (the site must make no third-party requests), an
em dash, or an invalid config. No dependencies beyond the standard library.
"""
import json, pathlib, re, sys
from html.parser import HTMLParser

ROOT = pathlib.Path(__file__).resolve().parent
EM_DASH = '\u2014'
WEBP_BUDGET = 2_500_000
errors = []


class P(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids, self.refs, self.res = set(), [], []

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if 'id' in a:
            self.ids.add(a['id'])
        if tag == 'a' and 'href' in a:
            self.refs.append(a['href'])
        for k in ('src', 'href'):
            if tag in ('img', 'link', 'script') and k in a:
                self.res.append(a[k])
        if tag == 'img':
            if not a.get('alt') and a.get('alt') != '' :
                errors.append(f'img without alt: {a.get("src")}')
            if 'width' not in a or 'height' not in a:
                errors.append(f'img without width/height: {a.get("src")}')
        if 'style' in a or tag == 'script':
            errors.append(f'inline style/script not allowed by the CSP: <{tag}>')


def local(path_str, page):
    p = path_str.split('#')[0].split('?')[0]
    if not p:
        return page
    f = ROOT / p.lstrip('/')
    if p.endswith('/'):
        f = f / 'index.html'
    return f


pages = {}
for f in sorted(ROOT.rglob('*.html')):
    p = P()
    p.feed(f.read_text(encoding='utf-8'))
    pages[f] = p

for f, p in pages.items():
    rel = f.relative_to(ROOT)
    for r in p.res:
        if re.match(r'https?://', r) and not r.startswith('https://jaychat.app/'):
            errors.append(f'{rel}: external resource {r}')
        elif not re.match(r'https?://', r) and not local(r, f).exists():
            errors.append(f'{rel}: missing resource {r}')
    for h in p.refs:
        if re.match(r'(https://|mailto:)', h):
            continue
        t = local(h, f)
        if not t.exists():
            errors.append(f'{rel}: broken link {h}')
        elif '#' in h and t in pages and h.split('#')[1] not in pages[t].ids:
            errors.append(f'{rel}: missing anchor {h}')

webp = sum(f.stat().st_size for f in ROOT.rglob('*.webp'))
if webp > WEBP_BUDGET:
    errors.append(f'webp total {webp} > {WEBP_BUDGET}')

for f in ROOT.rglob('*'):
    if f.is_file() and f.suffix in {'.html', '.css', '.json', '.xml', '.txt', '.svg', '.py', '.yml'}:
        if EM_DASH in f.read_text(encoding='utf-8'):
            errors.append(f'em dash in {f.relative_to(ROOT)}')

# GitHub Pages: the custom domain comes from site/CNAME, 404.html is used automatically.
if (ROOT / 'CNAME').read_text().strip() != 'jaychat.app':
    errors.append('site/CNAME must be jaychat.app')
sm = (ROOT / 'sitemap.xml').read_text()
for loc in re.findall(r'<loc>https://jaychat\.app(/[^<]*)</loc>', sm):
    if not local(loc, None).exists():
        errors.append(f'sitemap url without file: {loc}')
for need in ('robots.txt', '.well-known/security.txt', 'favicon.png', '404.html'):
    if not (ROOT / need).exists():
        errors.append(f'missing {need}')
sec = (ROOT / '.well-known/security.txt').read_text()
app_sec = ROOT.parent / 'src/client/calltype/web/.well-known/security.txt'
if app_sec.exists() and sec != app_sec.read_text():
    errors.append('security.txt differs from the app copy')

print(f'pages={len(pages)} webp_bytes={webp}')
if errors:
    print('\n'.join(errors))
    sys.exit(1)
print('site check OK')
