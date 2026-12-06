#!/usr/bin/env python3
"""Install Camoufox browser via GitHub mirror fallback.
The OCI box's IP range gets 504s from GitHub's release-asset edge
(objects.githubusercontent.com) while api.github.com works fine, so we
keep the official fetcher logic (version resolution, sha256 verify,
version.json) and only reroute the download transport through mirrors.

Verification is never optional here: the archive must match the sha256
digest that GitHub publishes for the release asset (the digest comes from
api.github.com, which is not mirrored). The library only warns and
installs anyway when an asset has no digest; an archive that came through
a third-party mirror is not installed unverified.

Usage:
  uv run --with camoufox python camoufox_fetch_mirror.py [VERSION]
"""
import sys
import requests
import camoufox.pkgman as pkgman

try:
    import camoufox.multiversion as multiversion
except ImportError:  # an older library layout without that module
    multiversion = None

MIRRORS = [
    "https://ghproxy.net/",
    "https://gh-proxy.com/",
    "https://ghfast.top/",
    "https://github.moeyy.xyz/",
    "https://hub.gitmirror.com/",
]
_orig_get = requests.get


def _mirrored_get(url, **kw):
    """requests.get that reroutes github.com asset URLs via mirrors."""
    if url.startswith("https://github.com/"):
        for m in MIRRORS:
            try:
                r = _orig_get(m + url, timeout=60, **kw)
                if r.status_code == 200:
                    print("[mirror ok] %s%s" % (m, url.split("/")[-1]))
                    return r
                print("[mirror %d] %s" % (r.status_code, m))
            except Exception as e:
                print("[mirror err] %s: %r" % (m, e))
        # last resort: direct (in case the edge recovered)
        print("[direct fallback] %s" % url)
        return _orig_get(url, **kw)
    return _orig_get(url, **kw)


requests.get = _mirrored_get
pkgman.requests.get = _mirrored_get

_orig_verify = pkgman.verify_sha256


def _strict_verify(buffer, expected, desc="asset"):
    """The library's own check, but a missing digest refuses the install."""
    if not expected:
        raise pkgman.CorruptedDownload(
            f"no sha256 digest is published for {desc}; an archive fetched "
            "through a mirror is not installed unverified")
    return _orig_verify(buffer, expected, desc)


# The name is bound where it is used: multiversion imports it directly, so
# replacing it in pkgman alone would leave the real call untouched.
for _module in (pkgman, multiversion):
    if _module is not None and hasattr(_module, "verify_sha256"):
        _module.verify_sha256 = _strict_verify

ver = sys.argv[1] if len(sys.argv) > 1 else None
f = pkgman.CamoufoxFetcher()
if ver:
    f.set_version(ver)
f.install()
print("INSTALL OK")
