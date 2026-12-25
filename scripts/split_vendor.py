"""把首屏 vendor 资源指向第二条隧道域名，用于 cpolar 免费版带宽分流。

cpolar 免费版单隧道实测 11-25 KB/s 且抖动大；同账号开两条隧道、把 vendor
分到第二个域名后，首屏聚合吞吐实测约 29 KB/s（约 2.6 倍）。免费版域名每次
重启都会变，所以不写死在仓库里，答辩当天现取现配。

用法（在项目根目录执行）：
    python scripts/split_vendor.py http://xxxxxx.r8.cpolar.cn   # 切到第二隧道
    python scripts/split_vendor.py --restore                    # 还原本地相对路径

只改 frontend/index.html，不用重启后端，刷新页面即可。
"""
import re
import sys
import pathlib

INDEX = (pathlib.Path(__file__).resolve().parents[1]
         / "campus-market-backend" / "frontend" / "index.html")
LOCAL_RE = re.compile(r'(href|src)="https?://[^"]+/vendor/')
BASE_RE = re.compile(r"window\.__ASSET_BASE = '[^']*';")


def main():
    if not INDEX.exists():
        print("找不到 index.html：%s" % INDEX)
        return 1
    text = INDEX.read_text(encoding="utf-8")
    # 先无条件还原，避免反复切换叠出两层域名
    text = LOCAL_RE.sub(r'\1="vendor/', text)

    arg = sys.argv[1] if len(sys.argv) > 1 else "--restore"
    if arg == "--restore":
        text = BASE_RE.sub("window.__ASSET_BASE = \'\';", text)
        print("已还原为本地相对路径")
    else:
        host = arg.rstrip("/")
        if not host.startswith("http"):
            print("域名要带 http:// 前缀，例如 http://abcd1234.r8.cpolar.cn")
            return 1
        text = text.replace('href="vendor/', 'href="%s/vendor/' % host)
        text = text.replace('src="vendor/', 'src="%s/vendor/' % host)
        text = BASE_RE.sub("window.__ASSET_BASE = \'%s\';" % host, text)
        print("vendor 已切到 %s（ECharts 懒加载同样走这个域名）" % host)
        print("切回本地：python scripts/split_vendor.py --restore")

    INDEX.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
