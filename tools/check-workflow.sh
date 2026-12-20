#!/bin/sh
# =============================================================================
# check-workflow.sh —— 推送前自检 .github/workflows/build.yml
#
# 为什么需要它：GitHub 的报错只有一句 "Invalid workflow file (Line: x, Col: y):
# An expression was expected"，既不说是哪类问题，也不会指出真正的原因。
# 本脚本把最常见的四类错误一次性查完：
#   ① YAML 本身能不能解析（缩进、Tab、重复键）
#   ② 每个 ${{ ... }} 是否为空 / 括号引号是否配对
#      —— 注意：GitHub 会扫描 run: 里的注释！在注释里写一个空的 ${{ }} 也会
#         直接判 "An expression was expected"，YAML 解析却完全正常，极难自查。
#   ③ 每个 run: 块过一遍 bash -n（先把 ${{ }} 换成占位符）
#   ④ inputs.* / steps.*.outputs / needs.* 引用的东西是否存在
#
# 用法：  sh tools/check-workflow.sh [path/to/build.yml]
# 退出码：0 = 全部通过；1 = 有问题（会逐条列出）
# =============================================================================
set -u

WF="${1:-.github/workflows/build.yml}"
[ -f "$WF" ] || { echo "❌ 找不到文件：$WF"; exit 1; }
echo "检查：$WF"
echo "------------------------------------------------------------"

python3 - "$WF" <<'PY'
import sys, re, subprocess, tempfile, os

path = sys.argv[1]
raw = open(path, encoding='utf-8').read()
fail = 0

def bad(msg):
    global fail
    fail = 1
    print("  ❌ " + msg)

# ---------- ① YAML 解析 + 重复键 ----------
try:
    import yaml
except ImportError:
    print("  ⚠️ 没装 pyyaml，跳过 YAML 解析（pip install pyyaml）")
    yaml = None

if yaml:
    class NoDup(yaml.SafeLoader):
        pass

    def mapping(loader, node, deep=False):
        seen = {}
        for k, v in node.value:
            key = loader.construct_object(k, deep=deep)
            if key in seen:
                bad("重复键 <%s>（第 %d 行）" % (key, k.start_mark.line + 1))
            seen[key] = loader.construct_object(v, deep=deep)
        return seen

    NoDup.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)
    try:
        doc = yaml.load(raw, Loader=NoDup)
        print("  ✅ YAML 解析通过")
    except Exception as e:
        bad("YAML 解析失败：%s" % e)
        doc = None
else:
    doc = None

# ---------- ② ${{ }} 体检（含注释里的） ----------
n_expr = 0
for m in re.finditer(r'\$\{\{(.*?)\}\}', raw, re.S):
    n_expr += 1
    line = raw[:m.start()].count("\n") + 1
    body = m.group(1).strip()
    if not body:
        bad("第 %d 行有空表达式 ${{ }} —— GitHub 会报 An expression was expected" % line)
        continue
    if body.count("(") != body.count(")"):
        bad("第 %d 行表达式括号不配对：${{ %s }}" % (line, body))
    if body.count("[") != body.count("]"):
        bad("第 %d 行表达式方括号不配对：${{ %s }}" % (line, body))
    if body.count("'") % 2:
        bad("第 %d 行表达式单引号个数为奇数：${{ %s }}" % (line, body))
# 未闭合的 ${{（只有左边）
for i, l in enumerate(raw.splitlines(), 1):
    if l.count("${{") != l.count("}}"):
        bad("第 %d 行 ${{ 与 }} 数量不等：%s" % (i, l.strip()[:70]))
if n_expr:
    print("  → 表达式共 %d 个，已逐个检查空值/括号/引号" % n_expr)

# ---------- ③ 每个 run: 块 bash -n ----------
if doc:
    blocks = 0
    for jn, job in (doc.get("jobs") or {}).items():
        for i, st in enumerate(job.get("steps", []), 1):
            run = st.get("run")
            if not run:
                continue
            blocks += 1
            src = re.sub(r'\$\{\{.*?\}\}', 'PLACEHOLDER', run, flags=re.S)
            fd, tmp = tempfile.mkstemp(suffix=".sh")
            os.write(fd, src.encode())
            os.close(fd)
            r = subprocess.run(["bash", "-n", tmp], capture_output=True, text=True)
            os.unlink(tmp)
            if r.returncode:
                bad("job=%s step=%d <%s> 的 run 块 bash -n 失败：%s"
                    % (jn, i, st.get("name", "?"), r.stderr.strip().splitlines()[:2]))
    print("  → run 块共 %d 个，已逐个 bash -n" % blocks)

# ---------- ④ 引用完整性 ----------
if doc:
    wf = doc.get(True) or doc.get("on") or {}
    inputs = set((wf.get("workflow_dispatch") or {}).get("inputs") or {})
    ids = {st["id"] for job in (doc.get("jobs") or {}).values()
           for st in job.get("steps", []) if "id" in st}
    jobs = set((doc.get("jobs") or {}).keys())

    used_in = set(re.findall(r'inputs\.([A-Za-z0-9_]+)', raw))
    if used_in - inputs:
        bad("引用了不存在的 inputs：%s" % ", ".join(sorted(used_in - inputs)))

    used_st = set(re.findall(r'steps\.([A-Za-z0-9_-]+)\.outputs', raw))
    if used_st - ids:
        bad("引用了不存在的 step：%s" % ", ".join(sorted(used_st - ids)))

    used_need = set(re.findall(r'needs\.([A-Za-z0-9_-]+)', raw))
    if used_need - jobs:
        bad("引用了不存在的 job：%s" % ", ".join(sorted(used_need - jobs)))

    matrix_used = set(re.findall(r'matrix\.([A-Za-z0-9_]+)', raw))
    print("  → inputs %d 个 / step id %s / job %s" % (len(inputs), sorted(ids) or "无", sorted(jobs)))
    if matrix_used:
        print("  → matrix 引用 %s（矩阵由 %s 动态生成，静态只做记录）"
              % (sorted(matrix_used), "meta" if "meta" in jobs else "-"))

print("------------------------------------------------------------")
print("✅ 全部通过，可以推送" if fail == 0 else "❌ 有问题，先按上面提示改")
sys.exit(1 if fail else 0)
PY
