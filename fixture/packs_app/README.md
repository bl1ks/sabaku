# packs_app

A Rails application that uses Sorbet and Packwerk. No database: `fixture/rails_app` covers
the boot, fork and per-child database recipes, and this app covers the two things a Sorbet and
Packwerk project adds. It installs `sorbet-runtime`, not the static checker: a campaign runs the
signatures, not `srb tc`.

- `packs/pricing/app/models/pricing.rb` uses `sig`, `T.let` and `T.must`. The signature blocks
  are type-level and carry no mutants; `T.*` call shapes are not mutants either, while the
  values beside them (`T.let("single", String)`) still are.
- `packs/pricing/app/models/money.rb` is a `T::Struct`. sorbet-runtime will not define a prop
  twice, so the file cannot be re-evaluated in a forked child; the runner measures each mutant in
  a fresh process and applies the mutation when Rails autoloads the file.
- The tests live only under `packs/pricing/test`. `test/e2e/packs_test.rb` runs a campaign
  against the package, so a test discovered there is what kills the mutants.
- `packwerk.yml`, the root `package.yml` and `packs/pricing/package.yml` make it a project that
  `bin/packwerk validate` accepts. Sabaku never runs packwerk; a boundary violation is static
  and cannot be killed by a test, so it is not a mutation verdict.

Run it in the `sabaku:rails` image, which mounts this repository at `/app`:

```sh
# from /app/fixture/packs_app
bundle exec packwerk validate
ruby /app/bin/sabaku run packs --exclude='packs/*/test/**/*' --setup=sabaku.rb --jobs=2
```
