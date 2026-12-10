# claude-dotfiles

chezmoi（dotfiles）で管理している Claude Code の設定を、Docker Sandboxes の claude に持ち込む mixin。

`settings.json` はマシンごとに生成するものでコミットしていない。使う前に生成し、ローカルのパスで参照する。

```bash
scripts/gen-claude-dotfiles.sh
sbx run claude --kit ./claude-dotfiles
```

## 仕組み

- `settings.json` を managed settings（`/etc/claude-code/managed-settings.d/50-dotfiles.json`）として置く。
  - sbx が書く `~/.claude/settings.json` の hooks とは合流するので、sbx の通知やセッション情報の送信はそのまま動く。
  - `model` などの単一の値は managed が優先される。ベース kit の `--kit-arg model=...` より managed の `model` が勝つ。
    `/model` で会話中に切り替えることはできるが、次の起動時には managed の値に戻る。
- statusLine は 1 つしか指定できないので、`statusline-wrapper.sh` が入力を
  sbx の `sbx-claude-hook claude-status`（デスクトップアプリへの送信）と自作の `statusline.sh`（端末への表示）の両方に流す。

## 更新

`settings.json` と `statusline.sh` は chezmoi のソースから生成する。直接編集しないこと。

```bash
scripts/gen-claude-dotfiles.sh          # 生成して更新
scripts/gen-claude-dotfiles.sh --check  # 手元のものが chezmoi の最新と一致するか確認
```

machineType は既定でこのマシンの chezmoi 設定から取る。`MACHINE_TYPE=work|personal` で上書きできる。
work では cybozu-ept のマーケットプレイスが入るので、サンドボックスの `github` secret を cybozu-ept 用の
トークンにしておくこと（chezmoi の `~/.sbxenv.yaml` で設定している）。
持ち込むキーは `scripts/gen-claude-dotfiles.sh` の allowlist で決めている。
