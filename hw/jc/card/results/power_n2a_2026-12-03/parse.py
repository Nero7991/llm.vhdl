import re,sys,glob
stages=["default","idle","stop_aclka","stop_bclk","stop_core","stop_all3","stop_all3_tj56","stop_all3_tj79","idle_tj56","idle_tj79","stop_all3_hbm0","idle_hbm0"]
rows=["Total On-Chip Power (W)","FPGA Power (W)","HBM Power (W)","Dynamic (W)","Device Static (W)","Junction Temperature (C)","Clocks","CLB Logic","Signals","Block RAM","URAM","HBM","MMCM","DSPs","GTY","HBM Static","Device Static"]
def get(t,r):
    m=re.search(r"^\|\s*"+re.escape(r)+r"\s*\|\s*([<\d.]+)",t,re.M); return m.group(1) if m else "-"
def vcc(t,rail):
    m=re.search(r"^\|\s*"+rail+r"\s*\|\s*([\d.]+)\s*\|\s*([\d.]+)\s*\|\s*([\d.]+)\s*\|\s*([\d.]+)",t,re.M); return "%s/%s"%(m.group(2),m.group(4)) if m else "-"
T={s:open("p_%s.rpt"%s).read() for s in stages}
print("%-24s"%"row"+"".join("%11s"%s[:11] for s in stages))
for r in rows: print("%-24s"%r[:24]+"".join("%11s"%get(T[s],r) for s in stages))
for rail in ["Vccint","Vccint_io","Vccbram","Vccaux","Vccaux_io","MGTYAVcc","MGTYAVtt","VCC_IO_HBM","VCC_HBM","VCCAUX_HBM"]:
    print("%-24s"%(rail+" I tot/stat")+"".join("%11s"%vcc(T[s],rail) for s in stages))
