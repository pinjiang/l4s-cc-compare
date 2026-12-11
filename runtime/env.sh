# l4s-cc-compare 捆绑 GStreamer 1.26 运行时环境加载器
# 用法: source runtime/env.sh   (然后运行 bin/ 下程序)
# 依赖: 目标机 glibc >= 2.38 (Ubuntu 24.04 / Debian 12 / 等效), x86_64
set -a
_here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
export LD_LIBRARY_PATH="$_here/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export GST_PLUGIN_SYSTEM_PATH_1_0="$_here/gstreamer-1.0"
export GST_PLUGIN_PATH="$_here/gstreamer-1.0"
export GST_PLUGIN_SCANNER="$_here/libexec/gst-plugin-scanner"
set +a
