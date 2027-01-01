"""The build's readings, each a word of build.sh. It runs nothing it reads.
  upstream <source>                                the ROCm version, options and targets upstream's workflows state
  plan <object> <measured.tsv> <targets> <limit>   the size every target's device code would come to, and the parts
  part <targets left out> <targets>                a part holds only targets upstream's HIP list leaves out
  check <folder> <targets> <shape.txt> <sdk>       the archive holds the files, needs and targets it should, and no more
"""
import getpass, json, os, re, socket, struct, subprocess, sys

def stop(why): sys.exit("STOPPED: " + why)
def text(path):
    with open(path, encoding="utf-8") as f: return f.read()
def split(targets):
    found = [t for t in targets.split(";") if t]
    if not found or len(set(found)) != len(found) or not all(re.fullmatch(r"gfx[0-9a-f]+", t) for t in found):
        stop(f"not a plain list of targets: {targets!r}")
    return found
def one(pattern, where, what):
    found = re.findall(pattern, where, re.M)
    if len(found) != 1: stop(f"upstream states {what} {len(found)} times, not once")
    return found[0]

def upstream(source):
    flows = os.path.join(source, ".github/workflows")
    release = text(os.path.join(flows, "release.yml"))
    parts = release.split("\n  ubuntu-24-rocm:\n")
    if len(parts) != 2: stop(f"upstream has the job ubuntu-24-rocm {len(parts) - 1} times, not once")
    job = re.split(r"\n  [A-Za-z0-9_-]+:\n", parts[1], maxsplit=1)[0]
    rocm = one(r'ROCM_VERSION: "([0-9.]+)"\s*$', job, "the job's ROCm version")
    every = split(one(r'^\s*gpu_targets:\s*"([^"]*)"\s*$', job, "the job's targets"))
    if "${{ env.CMAKE_ARGS }}" not in job: stop("the job does not pass env.CMAKE_ARGS")
    args = one(r'^  CMAKE_ARGS: "([^"]*)"\s*$', release, "CMAKE_ARGS").strip()
    if not re.fullmatch(r"(-D[A-Za-z0-9_]+=[A-Za-z0-9_.]+ ?)+", args): stop("CMAKE_ARGS are not plain -DNAME=value words")
    first = split(one(r'^\s*gpu_targets:\s*"([^"]*)"\s*$', text(os.path.join(flows, "build-cuda-windows.yml")), "its HIP release list"))
    strange = [t for t in first if t not in every]
    if strange: stop(f"the HIP release list names what the job does not: {strange}")
    rest = [t for t in every if t not in first]
    if not rest: stop("upstream's HIP release list holds every target of the job")
    print(f"ROCM='{rocm}'\nJOB_ARGS='{args}'\nFIRST='{';'.join(first)}'\nREST='{';'.join(rest)}'")

def device_code(path):
    """The bytes of device code each target has in an ELF file's .hip_fatbin section."""
    heads = subprocess.run(["readelf", "-SW", path], capture_output=True, text=True, check=True).stdout
    sizes = {}
    for off, size in re.findall(r"\.hip_fatbin\s+PROGBITS\s+\w+\s+(\w+)\s+(\w+)", heads):
        with open(path, "rb") as f:
            f.seek(int(off, 16)); data = f.read(int(size, 16))
        magic = b"__CLANG_OFFLOAD_BUNDLE__"; at = data.find(magic)
        while at >= 0:
            count, = struct.unpack_from("<Q", data, at + 24); entry = at + 32
            for _ in range(count):
                _, length, name = struct.unpack_from("<QQQ", data, entry); entry += 24
                target = data[entry:entry + name].decode().rpartition("--")[2]; entry += name
                if target.startswith("gfx"): sizes[target] = sizes.get(target, 0) + length
            at = data.find(magic, at + 1)
    return sizes

def plan(built, measured, targets, limit):
    limit, wanted, unit = int(limit), split(targets), device_code(built)
    missing = [t for t in wanted if not unit.get(t)]
    if missing: stop(f"the compiled file holds no device code for {missing}")
    rows = [line.split("\t") for line in text(measured).splitlines() if line and not line.startswith("#")]
    ratio = max(int(whole) / int(one_file) for _, one_file, whole in rows)
    size = {t: round(unit[t] * ratio) for t in wanted}
    print(f"one file to the whole library: {ratio:.2f} times at most, over {len(rows)} measured targets")
    for t in wanted: print(f"  {t}: {unit[t]} bytes in the file, about {size[t]} in the library")
    def total(part): return sum(size[t] for t in part)
    older = [t for t in wanted if re.fullmatch(r"gfx9[0-9a-f]{2}", t)]
    halves = [("rest-gfx9", older), ("rest-gfx1x", [t for t in wanted if t not in older])]
    halves = [{"part": name, "targets": ";".join(part)} for name, part in halves if part]
    print(f"ESTIMATE for all {len(wanted)}: {total(wanted)} bytes; the limit here is {limit}, and the linker's is {2**31}")
    for half in halves:
        print(f"ESTIMATE for {half['part']}: {total(half['targets'].split(';'))} bytes")
        if total(half["targets"].split(";")) > limit: stop(f"{half['part']} alone would be over the limit")
    whole = [{"part": "rest", "targets": ";".join(wanted)}]
    answer = "one" if total(wanted) <= limit else "two"
    print(f"DECISION: {answer} archive{'s' if answer == 'two' else ''}")
    print(f"plan={answer}\nparts={json.dumps(whole if answer == 'one' else halves)}\nhalves={json.dumps(halves)}")

def part(rest, targets):
    strange = [t for t in split(targets) if t not in split(rest)]
    if strange: stop(f"not among the targets left out: {strange}")

def check(folder, targets, shape, sdk):
    names, needs, wrong = set(), set(), []
    for root, _, files in os.walk(folder):
        for name in files:
            path = os.path.join(root, name); names.add(os.path.relpath(path, folder))
            if os.path.islink(path): continue
            with open(path, "rb") as f: data = f.read()
            if data[:4] == b"\x7fELF":
                out = subprocess.run(["readelf", "-dW", path], capture_output=True, text=True, check=True).stdout
                needs |= set(re.findall(r"\(NEEDED\).*\[(.*)\]", out))
            # NOTHING OF THE BUILDING MACHINE: a home folder, this account or host by name, a private address.
            me, host = re.escape(getpass.getuser().encode()), re.escape(socket.gethostname().encode())
            private = rb"(?<![0-9.])(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}(?![0-9.])"
            for found in re.findall(rb"/home/[\x21-\x7e]*|/" + me + rb"/[\x21-\x7e]*|" + host + rb"|" + private, data)[:5]:
                wrong.append(f"{name} holds {found.decode(errors='replace')!r}")
    needs = {n for n in needs if n not in {os.path.basename(x) for x in names}}
    found = {"file " + n for n in names} | {"needs " + n for n in needs}
    stated = {line for line in text(shape).splitlines() if line and not line.startswith("#")}
    differs = [f"the archive lacks: {x}" for x in sorted(stated - found)] + [f"the archive adds: {x}" for x in sorted(found - stated)]
    carried = {n for root, _, files in os.walk(os.path.join(sdk, "lib")) for n in files if ".so" in n} & {os.path.basename(x) for x in names}
    wrong += [f"{n} is a file of AMD's packages" for n in sorted(carried)]
    sizes = device_code(os.path.join(folder, "libggml-hip.so"))
    if set(sizes) != set(split(targets)): wrong.append(f"libggml-hip.so is for {sorted(sizes)}, not {targets}")
    for t, size in sorted(sizes.items()): print(f"device code for {t}: {size} bytes")
    if wrong: stop("the archive is not as it should be:\n  " + "\n  ".join(wrong))
    if differs: print("DIFFERS: " + "\nDIFFERS: ".join(differs)); sys.exit(3)
    print(f"the archive holds its {len(names)} files, needs {len(needs)} libraries of the machine, and nothing of this one")

words = {"upstream": upstream, "plan": plan, "part": part, "check": check}
if len(sys.argv) < 2 or sys.argv[1] not in words: sys.exit(__doc__)
words[sys.argv[1]](*sys.argv[2:])
