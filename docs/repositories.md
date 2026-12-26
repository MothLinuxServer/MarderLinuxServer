# Repositories

A repository is a directory with packages, the file `index` and its signature `index.sig`. Any web server can offer it. If a package is not there, emperor looks for it in the directories with the same name and `-2` to `-9` at the end, because a release on GitHub only holds 1000 files. emperor checks the signature of the index and the checksum of every package.

Each channel has its own directory. New packages go to rolling first, and stable gets a copy after they have been tested.

```sh
emperor-index rolling rolling x86_64 marder.key
publish/repo-check.sh rolling rolling x86_64 marder.pem recipes
publish/promote.sh rolling stable x86_64 marder.key
```

`marder.key` is the private key and `marder.pem` the public one. The private key never belongs on the web server or into a repository on GitHub.

## Checking

`repo-check.sh` reports everything that is wrong with a repository:

- a signature, channel or processor type that does not match
- missing, damaged or left over files
- missing dependencies
- packages that contain other files than they list, or a file that belongs to two packages

With the directory of the recipes as the last argument, it also reports recipes whose current package is missing.

## From rolling to stable

`promote.sh` makes stable equal to rolling. With names at the end, it copies only these packages and their dependencies:

```sh
publish/promote.sh rolling stable x86_64 marder.key nginx openssh
```

Both directories are checked before, and the new stable is checked before it replaces the old one. If anything is wrong, stable stays as it was.

A package in stable never changes its content. After a change, the `release` of its recipe has to be raised.

`tests/publish.sh REPOSITORY` tests both scripts with copies of some packages.
