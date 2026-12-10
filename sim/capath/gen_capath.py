#!/usr/bin/env python3
"""sim/capath/gen_capath.py -- the generated half of the card A path bench
(sim/capath/tb_card_apath.vhd, docs/2026-12-10_card-apath-bench.md).

    python3 sim/capath/gen_capath.py --repo REPO --out DIR [--top FILE] [--engine FILE]
                                     [--cref BIN]

Writes into DIR:

  card_ga_desc.vhd   THE CARD'S OWN unit A arm, cut at run time from the generated card top
                     (rtl/fk33_llama_top.vhd, `ga_desc : if A_DESC generate` .. its `end
                     generate;`), VERBATIM, inside an entity whose ports are the top-level
                     signals and ports the block reads and drives.  Their declarations are
                     copied from the same file, so a type or width change in the card top
                     reaches the bench without an edit.  The only lines added inside the block
                     are `mon_* <= <signal>;` monitors (passive, after its `begin`), which the
                     cut asserts it inserted and nothing else.
  capath_eng.vhd     an array-port face on hw/fk33/rtl/fk33_engine.vhd (its 28 named AXI
                     masters m00..m27 to vectors), port names read from the engine file.
  capath_vec.txt     the program, the HBM image (descriptor arena and weights) and the
  capath_rogue_vec.txt  expected y of every A job (the rogue variant is below).

THE PROGRAM is the TP3 die-0 token of sim/llama_top_dtbl_tp3_d0_xd_b4a2h64.hex (gen_layer_program
--shape sim --blocks 4 --attn-int 2 --attn-hd 64 --tp-die 0 --x-keep --x-tap norm_swg): the step
fields are DECODED FROM THAT COMMITTED TABLE and cross-checked field by field against
build_plan's steps (which also supply tensor names and out_mode).  The lever-off program is the
same plan with --x-keep alone (the card's current program).  A descriptors are built by
tools/gen_mv4i_desc.build_descriptor (the card's packer path, version 2 with the job index, cb_load,
sub-regions relocated by `pieces` as a lane-striped v2 manifest does) for one synthetic tensor per
A step (ref/card_apath_ref.c pack: IQ4_NL, random indices and scales, ROWS_IF 48 / AXI_DW 256).

THE VALUES.  Every non-A step is a producer the bench models: it writes its destination's
n_rows elements (LCG values) through the region file's group write port.  Every A job's x is
the region contents the model holds at its issue, and its expected y comes from
ref/matvec_int4.c (card_apath_ref mv).  The model refuses a program in which an A job reads a
region an A job wrote last (the exponent would then need seq_opdec's segment store).

THE ROGUE VARIANT (capath_rogue_vec.txt) adds one non-tap step that rewrites 8 elements of the
first tapped region between its tap's close and the consumer, which the program still flags
FLG_X_KEEP.  The RTL must copy (record dirty), raise err_xkeep_ref, and the values must be the
rewritten ones: the stimulus under which "skip over an overwritten x" fails by value.
"""
import argparse, copy, os, re, subprocess, sys

ROWS_IF, AXI_DW, NPW, NPS = 48, 256, 24, 3
ARENA = 0x10000          # 512-aligned (DESC_STRIDE)
SLOT = 512
TBASE = 0x100000         # first tensor piece
W_EXP, OSH = -14, 0
XAMP = 12000


def die(msg):
    sys.exit("CAPATH_GEN_FAILED: " + msg)


# ------------------------------------------------------------------ the ga_desc cut
SIG_IN = ["job_issue", "job_issue_oh", "job_opcode", "job_src", "job_dst", "job_dst_off",
          "job_n_rows", "job_n_cols", "job_flags", "job_epoch", "u_ack", "el_rdata",
          "x_rdata", "el_we", "el_wreg", "el_waddr", "el_wdata", "w_we", "cm_regd", "w_addr",
          "w_be", "w_data", "exp_rd_data", "exp_rd_valid", "smp_empty", "tp_a_err"]
SIG_OUT = ["ar_en", "ar_reg", "ar_addr", "aw_we", "aw_reg", "aw_addr", "aw_be", "aw_data",
           "a_exp_region", "a_exp_seg", "smp_be_we", "smp_be_msk", "smp_yexp_i", "smp_be_idx",
           "smp_be_dat", "smp_run", "f_lost_a"]
# vectors indexed by unit (U_A) or port (U_A): the wrapper exports element U_A
SIG_UNIT = ["u_ready", "u_done", "u_err", "u_start"]
SIG_PORT_OUT = ["ur_en", "ur_reg", "ur_addr", "uw_en", "uw_reg", "uw_addr", "uw_data"]
SIG_SLICE = {"u_done_epoch": "EPOCH_W", "u_y_exp": "EXP_W"}
TOP_PORTS = ["clk", "rst", "go", "seq_rst", "a_arena_base", "a_awaddr", "a_awvalid",
             "a_awready", "a_wdata", "a_wstrb", "a_wvalid", "a_wready", "a_bresp", "a_bvalid",
             "a_bready", "a_job_index", "a_jobs_issued", "a_x_we", "a_x_waddr", "a_x_wdata",
             "a_x_gwe", "a_x_gaddr", "a_x_gdata", "a_x_gbe", "a_x_exp", "err_xkeep_ref",
             "a_y_we", "a_y_addr", "a_y_data", "a_y_mask", "a_y_exp", "a_job_done",
             "a_job_err"]
GENERICS = ["LANES", "MANT_W", "EXP_W", "EPOCH_W", "REGMAX", "SMP_EN", "A_ROWS_IF",
            "A_DRAIN_WIDE", "A_X_WIDE", "A_X_TAP", "TP_RES3", "A_DESC", "A_N_JOBS",
            "A_X_KEEP", "A_X_PIPE", "A_PREFETCH"]
# the two top CONSTANTS the block reads; the bench computes them by these same expressions
CONSTS = {"GA_W": "constant GA_W    : natural := VN_W - LOG2L;",
          "A_MAXROWS": "constant A_MAXROWS : positive := region_max(SHAPE);"}
MON = ["io_xgo", "io_xdone", "io_dgo", "io_ddone", "ad_start", "ad_ready", "ad_done",
       "ad_ack", "jc_retire"]


def strip_comment(line):
    out, instr = [], False
    i = 0
    while i < len(line):
        c = line[i]
        if c == '"':
            instr = not instr
        if not instr and line.startswith("--", i):
            break
        out.append(c)
        i += 1
    return "".join(out)


def find_decl(lines, name, kind):
    """The whole declaration statement (to its ';', comments dropped) declaring `name`:
    kind 'signal' (architecture), 'port' or 'generic' (entity)."""
    if kind == "signal":
        for i, raw in enumerate(lines):
            ln = strip_comment(raw)
            if not re.match(r"^\s*signal\b", ln):
                continue
            txt, j = [ln], i
            while ";" not in txt[-1] and j + 1 < len(lines):
                j += 1
                txt.append(strip_comment(lines[j]))
            st = " ".join(t.strip() for t in txt)
            m = re.match(r"^signal\s+([\w\s,]+?)\s*:", st)
            if m and name in [x.strip() for x in m.group(1).split(",")]:
                return st[:st.index(";")].strip(), i
        return None, None
    pat = {"port": r"^\s*([\w\s,]+?)\s*:\s*(in|out|inout)\b",
           "generic": r"^\s*([\w\s,]+?)\s*:\s*(?!in\b|out\b)"}[kind]
    for i, raw in enumerate(lines):
        ln = strip_comment(raw)
        m = re.match(pat, ln)
        if not m or name not in [x.strip() for x in m.group(1).split(",")]:
            continue
        txt = [ln]
        j = i
        while ";" not in "".join(txt) and j + 1 < len(lines):
            # a port/generic list's last entry has no ';' before the closing ')'
            nxt = strip_comment(lines[j + 1])
            if kind != "signal" and re.match(r"^\s*\)\s*;", nxt):
                break
            if kind != "signal" and re.match(r"^\s*[\w]+\s*:", nxt):
                break
            j += 1
            txt.append(nxt)
        return " ".join(t.strip() for t in txt).rstrip().rstrip(";").strip(), i
    return None, None


def cut_ga_desc(top_path):
    src = open(top_path).read()
    lines = src.split("\n")
    try:
        a = lines.index("  ga_desc : if A_DESC generate")
    except ValueError:
        die("no `  ga_desc : if A_DESC generate` line in %s" % top_path)
    b = next((k for k in range(a, len(lines)) if lines[k] == "  end generate;"), None)
    if b is None:
        die("ga_desc has no `  end generate;`")
    block = lines[a:b + 1]
    beg = [k for k, l in enumerate(block) if l == "  begin"]
    if len(beg) != 1:
        die("ga_desc: expected exactly one `  begin` line, found %d" % len(beg))
    for c in CONSTS.values():
        if src.count(c) != 1:
            die("the card top no longer declares `%s` (the bench computes it that way)" % c)
    if src.count("VN_W    : positive := maximum(13, clog2(region_max(SHAPE) + 1));") != 1:
        die("VN_W's default moved; the bench computes GA_W from it")
    ctx_end = next(k for k, l in enumerate(lines) if l.startswith("entity fk33_llama_top"))
    ctx = [l for l in lines[:ctx_end] if re.match(r"^(library|use) ", l)]
    gens = []
    for g in GENERICS:
        d, _ = find_decl(lines[:ctx_end + 1200], g, "generic")
        if d is None:
            die("generic %s not found" % g)
        d = d.split(":=")[0].strip()
        gens.append(d)
    gens += ["GA_W : natural", "A_MAXROWS : positive"]
    ports = []
    for p in TOP_PORTS:
        d, _ = find_decl(lines, p, "port")
        if d is None:
            die("port %s not found" % p)
        m = re.match(r"^\s*([\w\s,]+?)\s*:\s*(in|out)\s+(.*)$", d)
        typ = m.group(3).split(":=")[0].strip()
        ports.append("%s : %s %s" % (p, m.group(2), typ))
    sigs, seen = [], set()
    arch = next(k for k, l in enumerate(lines) if l.startswith("architecture "))
    for s in SIG_IN + SIG_OUT + SIG_UNIT + SIG_PORT_OUT + list(SIG_SLICE):
        d, k = find_decl(lines[arch:], s, "signal")
        if d is None:
            die("signal %s not found" % s)
        if k in seen:
            continue
        seen.add(k)
        sigs.append(d + ";")
    # the types and constant the u-port arrays need
    extra = []
    for pat in (r"^\s*constant NPORT : natural := NUNIT \+ NVOP;",
                r"^\s*type nat_u\s+is array \(0 to NPORT-1\) of natural;",
                r"^\s*type sig_u\s+is array \(0 to NPORT-1\) of signed\(MANT_W-1 downto 0\);"):
        hit = [l for l in lines[arch:] if re.match(pat, l)]
        if len(hit) != 1:
            die("expected one line matching %s" % pat)
        extra.append(hit[0].strip())
    for c in ("constant VN_W_UNUSED : natural := 0;",):
        pass
    # ports of the wrapper for the internal signals
    pin, pout = [], []
    for s in SIG_IN:
        d = next(x for x in sigs if re.search(r"\b%s\b" % s, x.split(":")[0]))
        typ = d.split(":", 1)[1].split(":=")[0].strip().rstrip(";")
        pin.append("p_%s : in %s" % (s, typ))
    for s in SIG_OUT:
        d = next(x for x in sigs if re.search(r"\b%s\b" % s, x.split(":")[0]))
        typ = d.split(":", 1)[1].split(":=")[0].strip().rstrip(";")
        pout.append("p_%s : out %s" % (s, typ))
    for s in SIG_UNIT:
        pout.append("p_%s : out std_logic" % s)
    port_typ = {"ur_en": "std_logic", "uw_en": "std_logic", "ur_reg": "natural",
                "ur_addr": "natural", "uw_reg": "natural", "uw_addr": "natural",
                "uw_data": "signed(MANT_W-1 downto 0)"}
    for s in SIG_PORT_OUT:
        pout.append("p_%s : out %s" % (s, port_typ[s]))
    for s, w in SIG_SLICE.items():
        pout.append("p_%s : out std_logic_vector(%s-1 downto 0)" % (s, w))
    for m in MON:
        pout.append("mon_%s : out std_logic" % m)
    conn = ["  %s <= p_%s;" % (s, s) for s in SIG_IN]
    conn += ["  p_%s <= %s;" % (s, s) for s in SIG_OUT]
    conn += ["  p_%s <= %s(U_A);" % (s, s) for s in SIG_UNIT + SIG_PORT_OUT]
    conn += ["  p_%s <= %s((U_A+1)*%s-1 downto U_A*%s);" % (s, s, w, w)
             for s, w in SIG_SLICE.items()]
    k = beg[0]
    mon = ["    mon_%s <= %s;   -- CAPATH MONITOR (added by sim/capath/gen_capath.py)" % (m, m)
           for m in MON]
    body = block[:k + 1] + mon + block[k + 1:]
    added = [l for l in body if l not in block]
    if len(body) - len(block) != len(MON) or len(added) != len(MON):
        die("the monitor insertion changed more than the monitor lines")
    out = ["-- GENERATED by sim/capath/gen_capath.py from %s at run time: the card top's" % os.path.basename(top_path),
           "-- ga_desc arm, verbatim, plus passive monitors.  Do not edit; not committed."]
    out += ctx
    out += ["", "entity card_ga_desc is", "  generic("]
    out += ["    %s%s" % (g, ";" if i < len(gens) - 1 else "") for i, g in enumerate(gens)]
    out += ["  );", "  port("]
    allp = ports + pin + pout
    out += ["    %s%s" % (p, ";" if i < len(allp) - 1 else "") for i, p in enumerate(allp)]
    out += ["  );", "end entity;", "", "architecture card of card_ga_desc is"]
    out += ["  " + e for e in extra]
    out += ["  " + s for s in sigs]
    out += ["begin"] + conn + body + ["end architecture;", ""]
    return "\n".join(out), len(block)


# ------------------------------------------------------------------ the engine face
def engine_face(eng_path):
    s = open(eng_path).read()
    i = s.index("entity fk33_engine is")
    j = s.index("end entity", i)
    ent = "\n".join(strip_comment(l) for l in s[i:j].splitlines())
    for p in ("m00_axi_arvalid", "m27_axi_rdata", "d_y_data", "job_index", "hbm_aresetn"):
        if not re.search(r"\b%s\b" % p, ent):
            die("fk33_engine has no port %s" % p)
    nm = len(set(re.findall(r"\bm(\d\d)_axi_arvalid\b", ent)))
    if nm != 28:
        die("fk33_engine has %d masters, the bench serves 28" % nm)
    pm = []
    for n in range(28):
        p = "m%02d_axi_" % n
        hi = "%d" % n
        pm += ["      %sarvalid => m_arvalid(%s)," % (p, hi),
               "      %sarready => m_arready(%s)," % (p, hi),
               "      %saraddr => m_araddr(%d downto %d)," % (p, 33 * n + 32, 33 * n),
               "      %sarid => open," % p,
               "      %sarlen => m_arlen(%d downto %d)," % (p, 4 * n + 3, 4 * n),
               "      %sarsize => open," % p,
               "      %sarburst => open," % p,
               "      %srvalid => m_rvalid(%s)," % (p, hi),
               "      %srready => m_rready(%s)," % (p, hi),
               "      %srdata => m_rdata(%d downto %d)," % (p, 256 * n + 255, 256 * n),
               "      %srlast => m_rlast(%s)," % (p, hi),
               "      %srid => (others => '0')," % p,
               "      %srresp => \"00\"," % p,
               "      %sawvalid => open," % p,
               "      %sawready => '0'," % p,
               "      %sawaddr => open," % p,
               "      %sawid => open," % p,
               "      %sawlen => open," % p,
               "      %sawsize => open," % p,
               "      %sawburst => open," % p,
               "      %swvalid => open," % p,
               "      %swready => '0'," % p,
               "      %swdata => open," % p,
               "      %swstrb => open," % p,
               "      %swlast => open," % p,
               "      %sbvalid => '0'," % p,
               "      %sbready => open," % p,
               "      %sbid => (others => '0')," % p,
               "      %sbresp => \"00\"" % p + ("," if n < 27 else "")]
    txt = """-- GENERATED by sim/capath/gen_capath.py: an array-port face on hw/fk33/rtl/fk33_engine.vhd
-- (the card's engine cell) for sim/capath/tb_card_apath.vhd.  Not committed.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity capath_eng is
  generic(CB_STYLE : string; USE_XEXP_PORT : boolean; CHECK_JOB_INDEX : boolean;
          A_TILED : boolean; A_CLK_SPLIT : boolean; A_X_WIDE : boolean; X_PIPE : natural;
          SHAPE_FAST : boolean; FAST_POP : boolean; DESC_PREFETCH : boolean);
  port(
    core_clk, core_aresetn, hbm_aclk, hbm_aresetn : in std_logic;
    s_axi_awvalid : in std_logic; s_axi_awready : out std_logic;
    s_axi_awaddr : in std_logic_vector(11 downto 0);
    s_axi_wvalid : in std_logic; s_axi_wready : out std_logic;
    s_axi_wdata : in std_logic_vector(31 downto 0); s_axi_wstrb : in std_logic_vector(3 downto 0);
    s_axi_bvalid : out std_logic; s_axi_bready : in std_logic;
    s_axi_bresp : out std_logic_vector(1 downto 0);
    s_axi_arvalid : in std_logic; s_axi_arready : out std_logic;
    s_axi_araddr : in std_logic_vector(11 downto 0);
    s_axi_rvalid : out std_logic; s_axi_rready : in std_logic;
    s_axi_rdata : out std_logic_vector(31 downto 0);
    d_job_done, d_job_err : out std_logic;
    job_index : in std_logic_vector(31 downto 0);
    d_x_we : in std_logic; d_x_waddr, d_x_wdata : in std_logic_vector(15 downto 0);
    d_x_gwe : in std_logic; d_x_gaddr : in std_logic_vector(15 downto 0);
    d_x_gdata : in std_logic_vector(127 downto 0); d_x_gbe : in std_logic_vector(7 downto 0);
    d_x_exp : in std_logic_vector(31 downto 0);
    d_y_we : out std_logic; d_y_addr : out std_logic_vector(15 downto 0);
    d_y_data : out std_logic_vector(48*64-1 downto 0);
    d_y_mask : out std_logic_vector(47 downto 0); d_y_exp : out std_logic_vector(31 downto 0);
    m_arvalid : out std_logic_vector(27 downto 0); m_arready : in std_logic_vector(27 downto 0);
    m_araddr : out std_logic_vector(28*33-1 downto 0);
    m_arlen : out std_logic_vector(28*4-1 downto 0);
    m_rvalid : in std_logic_vector(27 downto 0); m_rready : out std_logic_vector(27 downto 0);
    m_rdata : in std_logic_vector(28*256-1 downto 0); m_rlast : in std_logic_vector(27 downto 0));
end entity;

architecture face of capath_eng is
begin
  u : entity work.fk33_engine
    generic map(CB_STYLE => CB_STYLE, CHECK_JOB_INDEX => CHECK_JOB_INDEX,
                USE_XEXP_PORT => USE_XEXP_PORT, A_TILED => A_TILED,
                A_CLK_SPLIT => A_CLK_SPLIT, A_X_WIDE => A_X_WIDE, X_PIPE => X_PIPE,
                SHAPE_FAST => SHAPE_FAST, FAST_POP => FAST_POP,
                DESC_PREFETCH => DESC_PREFETCH)
    port map(
      core_clk => core_clk, core_aresetn => core_aresetn, hbm_aclk => hbm_aclk,
      hbm_aresetn => hbm_aresetn, compute_halt => '0',
      s_axi_awvalid => s_axi_awvalid, s_axi_awready => s_axi_awready,
      s_axi_awaddr => s_axi_awaddr, s_axi_awprot => "000",
      s_axi_wvalid => s_axi_wvalid, s_axi_wready => s_axi_wready, s_axi_wdata => s_axi_wdata,
      s_axi_wstrb => s_axi_wstrb, s_axi_bvalid => s_axi_bvalid, s_axi_bready => s_axi_bready,
      s_axi_bresp => s_axi_bresp, s_axi_arvalid => s_axi_arvalid,
      s_axi_arready => s_axi_arready, s_axi_araddr => s_axi_araddr, s_axi_arprot => "000",
      s_axi_rvalid => s_axi_rvalid, s_axi_rready => s_axi_rready, s_axi_rdata => s_axi_rdata,
      s_axi_rresp => open,
      s_axix_awvalid => '0', s_axix_awready => open, s_axix_awaddr => (others => '0'),
      s_axix_awprot => "000", s_axix_wvalid => '0', s_axix_wready => open,
      s_axix_wdata => (others => '0'), s_axix_wstrb => "0000", s_axix_bvalid => open,
      s_axix_bready => '1', s_axix_bresp => open, s_axix_arvalid => '0',
      s_axix_arready => open, s_axix_araddr => (others => '0'), s_axix_arprot => "000",
      s_axix_rvalid => open, s_axix_rready => '1', s_axix_rdata => open, s_axix_rresp => open,
      d_job_done => d_job_done, d_job_err => d_job_err, job_index => job_index,
      d_x_we => d_x_we, d_x_waddr => d_x_waddr, d_x_wdata => d_x_wdata,
      d_x_gwe => d_x_gwe, d_x_gaddr => d_x_gaddr, d_x_gdata => d_x_gdata, d_x_gbe => d_x_gbe,
      d_x_exp => d_x_exp,
      d_y_we => d_y_we, d_y_addr => d_y_addr, d_y_data => d_y_data, d_y_mask => d_y_mask,
      d_y_exp => d_y_exp,
""" + "\n".join(pm) + "\n    );\nend architecture;\n"
    # every engine port the face maps must exist, and every engine port must be mapped
    eports = set(re.findall(r"^\s*(\w+)\s*:\s*(?:in|out)\b", ent, re.M))
    mapped = set(re.findall(r"(\w+)\s*=>", txt.split("port map(")[1])) - {"others"}
    if eports - mapped:
        die("fk33_engine ports the face does not map: %s" % sorted(eports - mapped))
    if mapped - eports:
        die("the face maps ports fk33_engine does not have: %s" % sorted(mapped - eports))
    return txt


# ------------------------------------------------------------------ the program
def load_G(repo):
    sys.path.insert(0, os.path.join(repo, "tools"))
    import gen_layer_program as G
    import gen_mv4i_desc as MD
    return G, MD


def decode_table(path):
    w = [int(l, 16) for l in open(path).read().split()]
    if len(w) % 8:
        die("%s is not whole 8-word headers" % path)
    out = []
    for i in range(0, len(w), 8):
        d0, d1, d3 = w[i], w[i + 1], w[i + 3]
        out.append(dict(opcode=d0 & 0xFF, flags=(d0 >> 8) & 0xFF, src=(d0 >> 16) & 0xFF,
                        dst=(d0 >> 24) & 0xFF, dst_off=(d0 >> 32) & 0xFFFFFFFF,
                        n_rows=d1 & 0xFFFFFFFF, n_cols=(d1 >> 32) & 0xFFFFFFFF,
                        out_mode=d3 & 0xFF, src2=(d3 >> 48) & 0xFF))
    return out


def plan(G, repo):
    s = G.mk_shape_scaled(4, 2, 64)
    lmw = G.lmhead_windows(s)
    if len(lmw) == 1:                      # gen_layer_program main's sim re-tile under --tp-die
        h = s.vocab_shard // 2
        lmw = [(0, h), (h, s.vocab_shard - h)]
    base = G.build_plan(s, lm_windows=lmw, tp_die=0)
    on, off = copy.deepcopy(base), copy.deepcopy(base)
    ntap = G.mark_x_tap(on, G.X_TAP_OPS["norm_swg"])
    kon = G.mark_x_keep(on)
    koff = G.mark_x_keep(off)
    tbl = decode_table(os.path.join(repo, "sim/llama_top_dtbl_tp3_d0_xd_b4a2h64.hex"))
    if len(tbl) != len(on):
        die("committed TP3 table has %d steps, build_plan %d" % (len(tbl), len(on)))
    for st, t in zip(on, tbl):
        for k, v in t.items():
            if getattr(st, k) != v:
                die("step %d field %s: table %r, build_plan %r" % (st.idx, k, v, getattr(st, k)))
    return s, on, off, ntap, kon, koff


def lcg_vals(seed, n, amp):
    x = (seed * 2654435761 + 12345) & 0xFFFFFFFF
    out = []
    for _ in range(n):
        x = (x * 1103515245 + 12345) & 0xFFFFFFFF
        out.append(((x >> 8) % (2 * amp + 1)) - amp)
    return out


def beat_hex(b):
    # 32 bytes, byte 0 in bits 7:0: print MSB byte first
    return b[::-1].hex()


def build(args, G, MD, cbv=False):
    """cbv: every A job j with j % 3 == 1 carries the second codebook (card_apath_ref pack
    CB 1), so consecutive jobs' codebooks differ and a skipped reload is visible in y
    (docs/2026-12-10_a-prefetch.md).  Writes capath_cbv_vec.txt only."""
    s, on, off, ntap, kon, koff = plan(G, args.repo)
    w = os.path.join(args.out, "tensors_cbv" if cbv else "tensors")
    os.makedirs(w, exist_ok=True)
    cref = args.cref
    nreg = G.NREGION
    # ---- the A jobs: tensors, descriptors, pieces
    mem = {}                                   # beat address (byte/32) -> 32 bytes
    ajobs = []
    nxt = TBASE
    for st in on:
        if st.opcode != G.OP_A_JOB:
            continue
        j = len(ajobs)
        path = os.path.join(w, "a%02d.mv4i" % j)
        r = subprocess.run([cref, "pack", path, str(st.n_rows), str(st.n_cols), str(W_EXP),
                            str(OSH), str(1000 + j), "1" if cbv and j % 3 == 1 else "0"])
        if r.returncode:
            die("card_apath_ref pack failed for A job %d" % j)
        h = MD.Mv4iHeader(path)
        data = open(path, "rb").read()
        w_off, s_off, _ = MD.check_bases(h)
        w_stride, s_stride = MD.layout_strides(h)
        wb, sb = MD.wbeats(h, st.n_rows), MD.sbeats(h, st.n_rows)
        pieces = {}
        for offs, stride, nb in ((w_off, w_stride, wb), (s_off, s_stride, sb)):
            for o in offs:
                pieces[o] = (nxt, stride)
                used = nb * 32
                for q in range(0, used, 32):
                    blk = data[o + q:o + q + 32]
                    if any(blk):
                        mem[(nxt + q) // 32] = blk
                nxt += ((used + 4095) // 4096) * 4096
        addr = ARENA + j * SLOT
        d = MD.build_descriptor(h, 0, st.n_rows, 0, out_mode=st.out_mode, cb_load=True,
                                addr_w=40, row_start=0, src_region=st.src, dst_region=st.dst,
                                dst_offset=st.dst_off, ordinal=st.ordinal,
                                src_region2=st.src2, const_base=st.const_base, const_exp=0,
                                job_index=j, pieces=pieces)
        bad = MD.rtl_would_reject(d, desc_addr=addr)
        if bad:
            die("A job %d (step %d) would be refused: %s" % (j, st.idx, bad))
        db = d.to_bytes()
        if len(db) > SLOT:
            die("descriptor larger than a slot")
        db = db + bytes(SLOT - len(db))
        for q in range(0, SLOT, 32):
            if any(db[q:q + 32]):
                mem[(addr + q) // 32] = db[q:q + 32]
        ajobs.append(dict(step=st.idx, path=path, wb=wb))
    if nxt >= (1 << 33):
        die("image past 33 bits")
    span = nxt // 32
    # ---- the values: producers and the A oracle, for a program variant
    def run_model(steps, rogue_after=None):
        reg = {r: [0] * 4096 for r in range(nreg)}
        rexp = {r: 0 for r in range(nreg)}
        last_a = {r: False for r in range(nreg)}
        prog, jobs = [], []
        for st in steps:
            rec = dict(st=st, writes=None, aj=None)
            if st.opcode == G.OP_END_TOKEN:
                prog.append(rec)
                continue
            if st.opcode == G.OP_A_JOB:
                aj = len(jobs)
                if st.src >= nreg:
                    die("A step %d reads no region" % st.idx)
                if last_a[st.src]:
                    die("A step %d reads region %d an A job wrote last" % (st.idx, st.src))
                x = reg[st.src][:st.n_cols]
                jobs.append((st, ajobs[aj]["path"], rexp[st.src], x))
                rec["aj"] = aj
                prog.append(rec)
                continue
            if st.dst >= nreg:
                die("producer step %d has no region destination" % st.idx)
            vals = lcg_vals(st.idx + 7, st.n_rows, XAMP)
            e = -10 - (st.idx % 3)
            rec["writes"] = (0, vals, e)
            reg[st.dst][:st.n_rows] = vals
            rexp[st.dst] = e
            last_a[st.dst] = False
            prog.append(rec)
            if rogue_after is not None and st.idx == rogue_after:
                class R(object):
                    pass
                rs = R()
                rs.idx, rs.opcode, rs.flags, rs.src, rs.dst = -1, G.OP_VEC_RES, 0, st.dst, st.dst
                rs.dst_off, rs.n_rows, rs.n_cols, rs.out_mode = 0, 8, 0, 0
                rv = lcg_vals(99991, 8, XAMP)
                reg[st.dst][16:24] = rv            # group 2 of the tapped region
                prog.append(dict(st=rs, writes=(16, rv, e), aj=None, rogue=True))
        # the oracle, one batch
        tag = ("cbv_" if cbv else "") + str(rogue_after or 0)
        jf = os.path.join(args.out, "jobs_%s.txt" % tag)
        of = os.path.join(args.out, "res_%s.txt" % tag)
        with open(jf, "w") as f:
            for st, path, xe, x in jobs:
                f.write("%s %d %d %d %d %s\n" % (path, xe, st.n_rows, st.n_cols, st.out_mode,
                                                 " ".join(map(str, x))))
        r = subprocess.run([cref, "mv", jf, of])
        if r.returncode:
            die("card_apath_ref mv failed")
        res = [l.split() for l in open(of).read().splitlines()]
        if len(res) != len(jobs):
            die("oracle returned %d results for %d jobs" % (len(res), len(jobs)))
        # second pass: A outputs land in the region model (A never feeds A here, checked above)
        return prog, res

    # rogue: the first tapped producer whose consumer keeps
    rog = next(st.idx for st in on if st.opcode != G.OP_A_JOB and st.flags & G.FLG_X_TAP)
    variants = ({"capath_cbv_vec.txt": None} if cbv
                else {"capath_vec.txt": None, "capath_rogue_vec.txt": rog})
    for fn, ra in variants.items():
        prog, res = run_model(on, ra)
        offmap = {st.idx: st.flags for st in off}
        L = []
        nstep = len(prog)
        L.append("HDR %d %d %d %d %d %d %d %d %d" % (
            nstep, len(ajobs), len(mem), span, ARENA, kon, koff, ntap,
            1 if ra is not None else 0))
        for a in sorted(mem):
            L.append("M %d %s" % (a, beat_hex(mem[a])))
        for rec in prog:
            st = rec["st"]
            fo = offmap.get(st.idx, st.flags)
            L.append("S %d %d %d %d %d %d %d %d %d %d %d" % (
                st.idx, st.opcode, st.src if st.src < 256 else 255, st.dst, st.dst_off,
                st.n_rows, st.n_cols, fo, st.flags, rec["aj"] if rec["aj"] is not None else -1,
                1 if rec.get("rogue") else 0))
            if rec["writes"] is not None:
                o, vals, e = rec["writes"]
                L.append("W %d %d %d %s" % (o, len(vals), e, " ".join(map(str, vals))))
            if rec["aj"] is not None:
                y = res[rec["aj"]]
                L.append("Y %s %s %s %d %s" % (y[0], y[1], y[2], st.out_mode, " ".join(y[3:])))
        open(os.path.join(args.out, fn), "w").write("\n".join(L) + "\n")
    print("CAPATH_GEN steps %d A_jobs %d beats %d span %d taps %d keeps_on %d keeps_off %d "
          "rogue_after_step %d" % (len(on), len(ajobs), len(mem), span, ntap, kon, koff, rog))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--top", default=None)
    ap.add_argument("--engine", default=None)
    ap.add_argument("--cref", required=True)
    a = ap.parse_args()
    top = a.top or os.path.join(a.repo, "rtl/fk33_llama_top.vhd")
    eng = a.engine or os.path.join(a.repo, "hw/fk33/rtl/fk33_engine.vhd")
    os.makedirs(a.out, exist_ok=True)
    txt, n = cut_ga_desc(top)
    open(os.path.join(a.out, "card_ga_desc.vhd"), "w").write(txt)
    open(os.path.join(a.out, "capath_eng.vhd"), "w").write(engine_face(eng))
    print("CAPATH_CUT ga_desc %d lines verbatim + %d monitors" % (n, len(MON)))
    G, MD = load_G(a.repo)
    build(a, G, MD)
    build(a, G, MD, cbv=True)


if __name__ == "__main__":
    main()
