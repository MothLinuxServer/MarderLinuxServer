import pathlib, sys, zipfile, re
sources = pathlib.Path(sys.argv[1])
vendor = pathlib.Path("vendor")
vendor.mkdir()
manifest = []
for line in pathlib.Path(sys.argv[2]).read_text().splitlines():
    filename = line.rsplit("/", 1)[-1]
    if not filename.endswith(".zip"):
        continue
    with zipfile.ZipFile(sources / filename) as archive:
        names = [n for n in archive.namelist() if not n.endswith("/")]
        module, _, tail = names[0].partition("@")
        version = tail.split("/", 1)[0]
        prefix = module + "@" + version + "/"
        packages = set()
        go_version = ""
        for name in names:
            if not name.startswith(prefix):
                raise ValueError(name)
            relative = name[len(prefix):]
            if relative == "go.mod":
                match = re.search(rb"(?m)^go\s+([0-9.]+)", archive.read(name))
                if match:
                    go_version = match[1].decode()
            target = vendor / module / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.read(name))
            if relative.endswith(".go") and not relative.endswith("_test.go"):
                directory = str(pathlib.PurePosixPath(relative).parent)
                packages.add(module if directory == "." else module + "/" + directory)
        manifest.append((module, version, go_version, sorted(packages)))
with (vendor / "modules.txt").open("w") as output:
    for module, version, go_version, packages in sorted(manifest):
        output.write("# " + module + " " + version + "\n## explicit")
        if go_version:
            output.write("; go " + go_version)
        output.write("\n" + "".join(p + "\n" for p in packages))
