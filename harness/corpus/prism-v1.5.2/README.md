# Pinned Prism corpus

The audit's parser corpus, copied byte-for-byte from the Prism repository.

| Field | Value |
| --- | --- |
| Source | https://github.com/ruby/prism |
| Tag | `v1.5.2` |
| Commit | `5446f7ba51718cb0abb684480feed730a459c6fd` |
| Valid fixtures | `fixtures/`, 962 files |
| Expected parse errors | `errors/`, 287 files |
| Runtime that runs them | Ruby 3.4.12, Prism 1.5.3 |

`MANIFEST.json` lists a SHA-256 for every file. Check a checkout with:

```sh
./bin/rt ruby -rjson -rdigest -e '
  root = "/app/harness/corpus/prism-v1.5.2"
  manifest = JSON.parse(File.read(File.join(root, "MANIFEST.json")))
  bad = manifest["sha256"].reject { |path, sha| Digest::SHA256.file(File.join(root, path)).hexdigest == sha }
  abort "corpus drift: #{bad.keys.first(5)}" unless bad.empty?
  puts "corpus ok: #{manifest["sha256"].size} files"'
```

## Why v1.5.2 and not 1.5.3

The host runs Ruby 3.4.12, which ships Prism 1.5.3, but the Prism repository has no
`v1.5.3` tag. The closest tagged corpus is `v1.5.2`. One expected-error fixture
(`cr_without_lf_in_percent_expression.txt`) parses on 1.5.3, so the audit records that
as corpus drift rather than as a sabaku defect. The valid fixtures are what the
invariant sweep uses; the error fixtures only check that `Source` raises `Sabaku::Error`
and not a random exception.

## Rules

- Do not edit a fixture. A minimal reproduction goes under `test/fixtures` or
  `harness/cases`, not into this tree.
- A file the runtime parser accepts is not an error fixture for this runtime. Record
  the drift; do not weaken the check.
