"""print the top functions of a cProfile dump by cumulative and by own time.
usage: profile_top.py PROF [FILTER_SUBSTRING]"""
import pstats
import sys

p = pstats.Stats(sys.argv[1])
flt = sys.argv[2] if len(sys.argv) > 2 else ""
p.sort_stats("cumulative")
print("```")
p.print_stats(flt, 40) if flt else p.print_stats(40)
p.sort_stats("tottime")
p.print_stats(30)
print("```")
