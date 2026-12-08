# 大規模 Rails アプリ（Redmine）での sabaku キャンペーン測定

> 測定日 2026-12-09。対象は redmine/redmine の `47fea98`（2026-12-07）。
> ホストは 20 コア・31GB の共有マシン、実行は Docker（ruby:3.4-slim）、
> テスト DB は SQLite。数値はすべてこの環境のもので、絶対値はホストで動く。

## 結論

- **suite の 68% は webhook のネットワーク検証。** 6,523 テストのうち
  5 秒以上の 44 本が 531 秒を占め、最長は 80.8 秒だった。webhook の
  4 ファイルを検疫すると coverage 収集は **901.1 秒 → 374.4 秒**、
  journal 163 mutant のキャンペーンは **1,059 秒 → 530.5 秒**になる。
- **固定費は suite 1 回分。** 検疫後の coverage はテスト実行 312.6 秒
  （84%）、snapshot 57.6 秒（15%）、boot とロード 1.7 秒。CI そのままの
  15 分に対して、検疫後は 6.2 分である。
- **どのキャンペーンも最初の mutant までに 6〜15 分待つ。** mutant を
  `--since` や `--diff` で絞っても coverage は全 suite を走るため、
  固定費は減らない。PR ごとの実行には向かない。
- **限界費は「選択されたテストを子で走らせる時間」。** 全 suite を
  対象にすると、選択テストは 1 mutant あたり中央値 63 本、最大 574 本。
  journal.rb 163 mutant の実測では runner 156.2 秒、直列合計 1,006.6 秒
  （jobs=8 で 6.44 倍）。`app/models` の全数は **約 2.5 時間**、
  webhook 検疫と alias 8 ファイル除外を入れた推奨範囲は
  **約 1.75 時間**と見積もる。
- **fork isolation は Redmine の alias 再定義と相性が悪い。**
  「alias してから同じ名前を定義し直す」8 ファイル（issue、member、
  project、user、version、custom_field_enumeration、enumeration、
  issue_category）は、子での再評価が再帰する。`issue.rb` では 85 mutant
  中 71 が unverified kill で error になった。この 8 ファイルだけで
  2,390 mutant（`app/models` の 28%）である。
- **verdict が jobs で変わる。** attachment のテストは並列実行で
  thumbnail 再利用の結果が変わり、jobs=1 の 43 killed が jobs=2 では
  44 killed になった。性能値を読む前に、flaky テストの隔離が必要である。

## 対象

| 項目 | 値 |
| --- | --- |
| リポジトリ | `redmine/redmine` 47fea98（2026-12-07） |
| フレームワーク | Rails 8.1.4.1、Ruby 3.4.12、Minitest |
| 規模 | `app/` `lib/` `test/` で 786 ファイル、167,193 行 |
| モデル | `app/models` 84 ファイル、21,316 行、8,575 mutant（`--per-line=1`） |
| suite | `bin/rails test`: 6,523 runs、35,600 assertions、792.0 秒（verbose 再実行 779.8 秒）、0 failures、11 skips |
| DB | SQLite（Redmine CI の sqlite3 レッグと同じ） |
| 範囲 | `test/**/*_test.rb` から `test/system` を除いたもの（Rails の runner と同じ） |
| イメージ | `bench/app/Dockerfile`（Ruby 3.4 + Redmine の bundle + SCM/ImageMagick/pandoc） |

Redmine のテストは `fixtures :all` と transactional tests を使い、
transaction 系と nested-set 系の少数のテストだけが非 transactional である。
この混在が、子の DB を「クリーンな schema」ではなく「親の DB のコピー」に
している理由である（後述）。

## 方法

`bench/app/one.rb` が 1 キャンペーンを測る。`bench/one.rb` と同じく
ライブラリの seam を prepend で包むので、測っているのは利用者が実行する
コードそのものである。位相は次のとおり。

| 位相 | 内容 |
| --- | --- |
| `boot_require` | `require ./config/environment`（Rails の boot） |
| `test_load` | テストファイルのロードとテスト id の発見 |
| `boot_after_boot` | `Rails.application.eager_load!` |
| `coverage` | 親での直列 coverage 収集（1 テスト 1 回） |
| `snapshot` / `diff` | coverage 収集のうち、テスト実行以外の記帳 |
| `runner` | mutant プール（fork、選択テスト、verdict） |

`coverage_outer` は `coverage` を含む外側の値で、内訳は `snapshot` と
`test_s`（各テストの親側所要時間）で分かる。子で走るテストの時間は親から
見えないので、mutant ごとの時間は JSON レポートの `duration` を使う。

### 子の DB

親は coverage 収集で suite を 1 回走らせる。Rails は fixtures を
プロセスごとに一度だけロードし、その行は親の DB にコミットされる。
子がクリーンな schema のコピーを持つと、fixture 行はそこに無い。
親の DB をコピーした子では `Project.count` が 6 で、fixture に依存する
テストが通ることを確認した。

そのため `bench/app/redmine.rb` は `child_start` で親の
`db/test.sqlite3` をコピーする。非 transactional なテストが同じ
ファイルを壊さないための隔離でもある。親は `before_fork` で
`clear_all_connections!` のあと WAL を checkpoint し、コピーが
`-wal` を含まなくても完全になるようにしている。

### Prism

Redmine の lock は Prism 2.1 を解決し、そこでは
`Prism::MissingNode` が存在しない。sabaku の call operator はこれを
参照するので、`bundle exec` の下では campaign が起動しない。
`bench/app/setup.sh` は `Gemfile.local` で `prism ~> 1.9` に固定して
回避する。これは harness の回避策であり、エンジンが Prism 2 に
対応したという意味ではない。

## 結果

### 固定費

| 位相 | 秒 | 割合 |
| --- | ---: | ---: |
| テスト実行（`test_s` の合計） | 837.8 | 93.0% |
| Coverage snapshot | 58.9 | 6.5% |
| Coverage diff | 2.3 | 0.3% |
| Rails boot | 0.96 | 0.1% |
| テストファイルのロード | 0.58 | 0.1% |
| eager load | 0.14 | 0.0% |
| **coverage 合計** | **901.1** | **100%** |

参考: 素の `bin/rails test` は 792.0 秒。coverage 下のテスト実行合計は
837.8 秒で、+5.8% は Coverage の計測とアダプタの呼び出しの分である。

テスト時間の分布（n=6,523）:

| 中央値 | p95 | p99 | 最大 |
| ---: | ---: | ---: | ---: |
| 15.3ms | 188.5ms | 1.105s | 80.77s |

中央値は 15ms だが平均は 128ms で、合計は少数の遅いテストに強く偏る。
最大の 1 本が 80.8 秒で、これは合計の 9.6% を占める。既定の timeout
5 秒は p99 の 1.1 秒に対して十分だが、この 1 本を選択する mutant は
5 秒では足りない。

### ランナー: attachment.rb、attachment_test のみ（jobs スケーリング）

`app/models/attachment.rb` の 103〜260 行（65 mutant、covered 59）を、
`test/unit/attachment_test.rb`（59 テスト）だけで回した。固定費を小さく
してランナーだけを見るための実験である。2 rep の中央値:

| jobs | coverage | runner | wall | 速度向上 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 2.62s | 5.19s | 7.93s | 1.00× |
| 2 | 2.58s | 2.84s | 5.54s | 1.83× |
| 4 | 2.62s | 1.63s | 4.37s | 3.18× |

jobs=4 の並列効率は 80%。mutant あたりの runner は jobs=1 で約 88ms
（59 mutant）。この範囲では fork と DB コピーの固定費が支配的で、
選択テストは数本しかない。

この実験で jobs=8 は 65 mutant 中 4 件が error で終了した。
`AttachmentTest#test_should_reuse_thumbnail` が「ファイルを 2 回ロード
しただけ」でも落ち、kill の検証が通らないためである。jobs=1 の
43 killed が jobs=2 では 44 killed になっており、並列度を変えると
verdict が変わることも確認した。性能の前にテストの安定性の問題である。

### フル suite + journal.rb（jobs=8）

`app/models/journal.rb` の 163 mutant を、フル suite の選択で jobs=8 で
回した。固定費を含むキャンペーン全体の実測である。

| 項目 | 値 |
| --- | ---: |
| coverage | 902.8s |
| runner | 156.2s |
| wall | 1,059.1s |
| mutant | 163（uncovered 11、skipped 1、timeout 8） |
| score | 71.5%（108/151） |
| 選択テスト（1 mutant あたり） | 中央値 63、p95 458、最大 574 |
| mutant の所要時間 | 中央値 0.69s、p95 56.2s、最大 60.0s |
| 直列合計 | 1,006.6s |
| jobs=8 の実効並列度 | 6.44× |

- 選択テストの中央値が 63 本なのは、journal の行が issue の
  functional test 数百本に触られるためである。ユニットテストだけを
  相手にした ActiveSupport の測定とは、1 mutant の重さが桁で違う。
- mutant の中央値は 0.69 秒と短い。重いのは裾で、8 件が timeout 60 秒に
  当たり、直列合計 1,006.6 秒のうち 480 秒（48%）を占める。
- 8 件の timeout は、選択テストの合計が 60 秒を超える mutant である。
  選択テストは最大 574 本あり、1 mutant の実行が 60 秒を超える。
  webhook を検疫しても同じ 8 件が timeout したので、原因は webhook の
  80.8 秒テストではない。

### webhook 検疫後の再測定（journal、jobs=8）

suite の尾を占める webhook 4 ファイルを検疫して、同じ journal 163
mutant を回した。

| 項目 | 値 |
| --- | ---: |
| test id | 6,439（webhook 4 ファイル、84 テストを除外） |
| coverage | 374.4s |
| runner | 156.0s |
| wall | 530.5s |
| 選択テスト（1 mutant あたり） | 中央値 63、p95 456、最大 572 |
| 直列合計 | 1,003.2s |
| 実効並列度 | 6.43× |

- 固定費は 901.1 → 374.4 秒（-58%）。runner は 156.2 → 156.0 秒で
  変わらない。webhook は coverage の固定費だけを膨らませていた。
- timeout 8 件と verdict（killed 108、survived 35）は検疫前と同じ。
  webhook 検疫は性能の尾を削るが、選択テストの多い mutant の
  60 秒超えは別に残る。

## コストモデル

キャンペーンの wall は次で近似できる。

```
wall(M, j) ≈ fixed + b × M / s(j)
```

`fixed` は coverage 収集の実測値（CI そのまま 901 秒、webhook 検疫後
374 秒）である。

`M` は mutant 数、`b` は 1 mutant あたりの直列コスト（選択テストの実行 +
fork + DB コピー）、`s(j)` は jobs に対する実効並列度である。
attachment の小さな範囲で `s(1)=1`、`s(2)=1.83`、`s(4)=3.18`、
journal のフル suite で `s(8)=6.44` を実測した。

CI そのまま（webhook 検疫なし、`app/models` 全数）は 8,575 mutant。
`b=6.62` 秒（timeout 60 秒の実測）、`uncovered` を journal と同じ 6.7% と置くと、

```
902.8 + 6.62 × 8,575 × 0.933 / 6.44 ≈ 9,100 秒 ≈ 2.5 時間
```

推奨範囲（webhook 検疫 + alias 8 ファイル除外）は 6,185 mutant。

```
374.4 + 6.60 × 6,185 × 0.933 / 6.43 ≈ 6,300 秒 ≈ 1.75 時間
```

どちらも timeout 60 秒の実測から出した推定で、8 件の timeout を
60 秒のまま数えている。timeout を 120 秒にするとこの 8 件は完走し得るが、
その分だけ直列コストが増える。

## 判定

- **PR ごとの実行は無理。** webhook を検疫しても固定費は 6.2 分あり、
  1 mutant のキャンペーンでも PR の待ち時間としては長い。`--since` や
  `--diff` は mutant 数を減らすが、coverage は全 suite を走る。
- **ファイル単位なら nightly に載る。** journal.rb の 163 mutant は
  検疫後 530.5 秒（約 8.8 分）で、CI そのままの 1,059 秒の半分。
- **推奨範囲（webhook 検疫 + alias 8 ファイル除外）は約 1.75 時間。**
  6,185 mutant を jobs=8、timeout 60 秒で回す推定である。CI そのままの
  2.5 時間より短く、exit 2 の原因（alias の再帰）も避けられる。
- **alias 8 ファイル（2,390 mutant）は fork では測れない。**
  process isolation は attachment.rb では動いた（1 mutant、5.4 秒）が、
  issue.rb は app の `acts_as_attachable` が定義される前に最初のロードが
  走り、`NoMethodError` で起動できない。この 2,390 mutant は現状
  スコープ外で、エンジンかアプリ側の対応が要る。
- 受け入れ可能な wall は CI の予算次第で、この測定からは決まらない。
  判断材料として、検疫後の固定費 6.2 分・mutant あたり 1.03 秒
  （jobs=8、journal の選択）を置く。

## 限界

- ホストは共有で、load average は 1.0〜1.5 程度。絶対値はホストで動く。
  位相の割合と 1 mutant あたりのコストが持ち運べる部分である。
- coverage は `Coverage.start` 以降にロードされたものすべてを計測する。
  Rails の gem は `config/environment` でロードされるため、アプリの
  ファイル以外も計測対象になる。sabaku の実際の挙動だが、アプリだけを
  測るより重い。
- SQLite は Redmine の CI の 1 レッグであり、production の DB ではない。
  MySQL / PostgreSQL では 1 テストあたりのコストが変わる。
- `test/system` は CI の `bin/rails test` も走らせないため、対象外。
- ランナーのスケーリングは attachment の小さな範囲と journal の 1 点で
  測った。journal の jobs=8 は 1 回だけの測定で、rep 間の verdict 一致は
  確認していない。attachment では jobs を変えると verdict が変わった。
- timeout 60 秒はテスト時間の分布から較正した値ではない。選択テストの
  合計が 60 秒を超える 8 mutant が timeout し、直列合計の 48% を占めた。
  webhook を外しても残るので、選択本数そのものが原因である。
- webhook の検疫はベンチマークのためのスコープ変更である。Redmine の
  CI は 4 ファイルを実行しており、検疫前の数字（901 秒）も併記した。
- alias 8 ファイルは fork の対象外にした。process isolation は
  attachment.rb では動いたが、issue.rb は `acts_as_attachable` の
  ロード順で起動できない。2,390 mutant は未測定である。

## 再現

```sh
bench/app/setup.sh /tmp/redmine

docker run --rm \
  -v /tmp/redmine:/app -v "$PWD:/sabaku:ro" -v /tmp/out:/out \
  -w /app --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -e SABAKU_APP_SKIP_FILES=webhook \
  sabaku:redmine bundle exec ruby /sabaku/bench/app/one.rb \
  --setup=/sabaku/bench/app/redmine.rb --paths=app/models \
  --exclude='app/models/{issue,member,project,user,version,custom_field_enumeration,enumeration,issue_category}.rb' \
  --limit=200 --jobs=8 --timeout=60 --output=/out/report.json
```

上の表の journal 163 mutant は、同じコマンドで
`--paths=app/models/journal.rb --limit=163` にしたものである。

`bench/app/README.md` に、位相の読み方と harness が置いた前提
（Prism の pin、子 DB のコピー、verdict 一致ゲート）をまとめてある。
