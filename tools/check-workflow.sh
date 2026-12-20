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

# ---------- ⑤ run 块里的 shell 变量有没有定义 ----------
# 每一步的 run: 都是一个独立的 bash，上一步的局部变量到这里就没了。
# workflow 里写 ${CPU_TAG}，而 CPU_TAG 只在上一 step 里赋过值：
# YAML 合法、bash -n 也合法，只有真跑起来才 "CPU_TAG: unbound variable"，
# 撞上 set -u 直接失败（v4.3.7 就死在这行）。
ASSIGN_RE = re.compile(r'(?:^|[\s;&|(])"?([A-Za-z_][A-Za-z0-9_]*)=')
VARUSE_RE = re.compile(r'\$\{([A-Za-z_][A-Za-z0-9_]*)[^}]*\}|\$([A-Za-z_][A-Za-z0-9_]*)')

if doc:
    BUILTIN = {
        "GITHUB_WORKSPACE", "GITHUB_ENV", "GITHUB_OUTPUT", "GITHUB_PATH",
        "GITHUB_SHA", "GITHUB_REF", "GITHUB_REF_NAME", "GITHUB_HEAD_REF",
        "GITHUB_BASE_REF", "GITHUB_RUN_NUMBER", "GITHUB_RUN_ID",
        "GITHUB_RUN_ATTEMPT", "GITHUB_REPOSITORY", "GITHUB_REPOSITORY_OWNER",
        "GITHUB_EVENT_NAME", "GITHUB_EVENT_PATH", "GITHUB_ACTOR",
        "GITHUB_ACTIONS", "GITHUB_WORKFLOW", "GITHUB_JOB", "GITHUB_TOKEN",
        "RUNNER_OS", "RUNNER_ARCH", "RUNNER_TEMP", "RUNNER_TOOL_CACHE",
        "RUNNER_NAME", "HOME", "PATH", "PWD", "OLDPWD", "USER", "LOGNAME",
        "HOSTNAME", "SHELL", "PPID", "BASH_SOURCE", "BASH_VERSION", "IFS",
        "RANDOM", "SECONDS", "LINENO", "TMPDIR", "LANG", "LC_ALL", "TERM",
        "CI", "DEBIAN_FRONTEND", "HOSTTYPE", "MACHTYPE", "OSTYPE",
        "BASH_SUBSHELL", "FUNCNAME", "REPLY", "OPTARG", "OPTIND",
    }

    def indirect_assigned(src):
        """fn() { ... eval "$1=..." ... } 配合 fn NAME ... —— 第一个参数被当成变量名赋值"""
        out = set()
        lines = src.splitlines()
        for i, ln in enumerate(lines):
            mf = re.match(r'\s*([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{', ln)
            if not mf:
                continue
            body, depth = [ln], ln.count("{") - ln.count("}")
            j = i + 1
            while j < len(lines) and depth > 0:
                body.append(lines[j])
                depth += lines[j].count("{") - lines[j].count("}")
                j += 1
            if re.search(r'eval\s+"?\$1=', "\n".join(body)):
                for mc in re.finditer(r'\b' + re.escape(mf.group(1)) +
                                      r'\s+"?([A-Za-z_][A-Za-z0-9_]*)', src):
                    out.add(mc.group(1))
        return out

    n_var = 0
    for jn, job in (doc.get("jobs") or {}).items():
        known = set((doc.get("env") or {}).keys()) | set((job.get("env") or {}).keys())
        for st in job.get("steps", []):
            run = st.get("run")
            if not run:
                continue
            src = re.sub(r'\$\{\{.*?\}\}', 'PLACEHOLDER', run, flags=re.S)

            # 本块里“赋过值”的名字：直接赋值、for 循环变量、read、export、函数间接赋值
            assigned = set(ASSIGN_RE.findall(src))
            assigned |= set(re.findall(r'\bfor\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\b', src))
            assigned |= set(re.findall(r'\bread\s+(?:-[a-zA-Z]+\s+)*([A-Za-z_][A-Za-z0-9_]*)', src))
            assigned |= set(re.findall(r'\bexport\s+([A-Za-z_][A-Za-z0-9_]*)', src))
            assigned |= indirect_assigned(src)
            avail = known | set((st.get("env") or {}).keys()) | assigned

            seen = {}
            for m in VARUSE_RE.finditer(src):
                name = m.group(1) or m.group(2)
                seen.setdefault(name, src[:m.start()].count("\n"))
            for name in seen:
                n_var += 1
                if name not in avail and name not in BUILTIN:
                    bad("job=%s 步骤 <%s> 用了本步未定义的 $%s —— 本步没赋值，"
                        "也不是 env / GITHUB_ENV 传进来的（跨步骤的局部变量在 set -u 下必炸）"
                        % (jn, st.get("name", "?"), name))

            # 写进 GITHUB_ENV 的名字，后续步骤才算“有定义”
            if "GITHUB_ENV" in src:
                for m2 in re.finditer(r'echo\s+"([A-Za-z_][A-Za-z0-9_]*)=', src):
                    known.add(m2.group(1))
                for m3 in re.finditer(r'for\s+[A-Za-z_][A-Za-z0-9_]*\s+in\s+([A-Z][A-Z0-9_ \t]+)', src):
                    known.update(t for t in m3.group(1).split() if re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', t))
    print("  → run 块里引用 shell 变量 %d 处，已比对 env / GITHUB_ENV / 本块赋值" % n_var)

# ---------- ⑥ 版本三处是否一致 ----------
# 发布页显示的是 workflow env 里的 SYSTEM_VERSION；它和 VERSION 首行不一致的话，
# 构建第一步就会失败，先在这里看一眼更省事。
try:
    _mv = re.search(r'^\s*SYSTEM_VERSION:\s*"([^"]+)"', raw, re.M)
    _ms = re.search(r'^\s*SYSTEM_SLUG:\s*"([^"]+)"', raw, re.M)
    _root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(path))))
    _mp = os.path.join(_root, "VERSION")
    _vf = open(_mp, encoding='utf-8').readline().strip() if os.path.exists(_mp) else "(找不到 VERSION)"
    if _mv:
        print("  → 版本：workflow=<%s>  VERSION=<%s>" % (_mv.group(1), _vf))
        if _mv.group(1) != _vf:
            bad("SYSTEM_VERSION 与 VERSION 首行不一致（构建第一步就会失败）")
        if _ms and _ms.group(1) != _mv.group(1).replace(" ", ""):
            bad("SYSTEM_SLUG 与 SYSTEM_VERSION 应当只差一个空格")
except Exception as _e:
    print("  ⚠️ 版本一致性检查跳过：%s" % _e)

print("------------------------------------------------------------")
print("✅ 全部通过，可以推送" if fail == 0 else "❌ 有问题，先按上面提示改")
sys.exit(1 if fail else 0)
PY
