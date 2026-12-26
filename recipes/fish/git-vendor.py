import json, os, pathlib, shutil, sys, tomllib
root = pathlib.Path.cwd()
vendor = root / "vendor"
vendor.mkdir(exist_ok=True)
manifests = []
for p in (root / "git-sources").rglob("Cargo.toml"):
    try:
        data = tomllib.loads(p.read_text())
        name = data.get("package", {}).get("name")
        if name:
            manifests.append((name, p.parent))
    except (ValueError, OSError):
        pass
for name, version, source in json.loads(sys.argv[1]):
    matches = [p for n, p in manifests if n == name]
    if len(matches) != 1:
        raise ValueError((name, matches))
    path = matches[0]
    (path / ".cargo-checksum.json").write_text('{"files":{},"package":null}')
    (vendor / (name + "-" + version)).symlink_to(os.path.relpath(path, vendor), target_is_directory=True)
