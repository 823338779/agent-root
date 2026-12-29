#!/usr/bin/env bash
set -euo pipefail

# 从脚本位置定位桌面入口，允许在任意工作目录调用。
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ "$OSTYPE" == darwin* ]]; then
  # 仅为中控和它启动的进程补充路径，不修改用户的 shell 配置。
  if [[ -z "${JAVA_HOME:-}" ]] && jdk="$(/usr/libexec/java_home -F -v 21 2>/dev/null)"; then
    export JAVA_HOME="$jdk"
  fi
  if [[ -n "${JAVA_HOME:-}" ]]; then
    export PATH="$JAVA_HOME/bin:$PATH"
  fi
  if ! command -v mvn >/dev/null; then
    export PATH="$PATH:/Applications/IntelliJ IDEA.app/Contents/plugins/maven-plugin/lib/maven3/bin"
  fi
  if ! command -v npm >/dev/null; then
    export PATH="/opt/homebrew/opt/node@24/bin:/usr/local/opt/node@24/bin:$PATH"
  fi
  export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
fi

for python in python3 python python3.12 python3.13 python3.14 python3.11; do
  if command -v "$python" >/dev/null && "$python" -c 'import sys, tkinter; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
    exec "$python" "$SCRIPT_DIR/app.py" "$@"
  fi
done
echo '启动中控需要 Python 3.11+ 和 Tk。macOS 可执行 brew install python-tk@3.12。' >&2
exit 1
