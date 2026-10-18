# Chizu (transit-app): read before any map work

- The owner's map rules live in `IDEAS.md` in this repo (moved here 2026-10-18 from `~/Claude/transit/IDEAS.md`; the web map project is no longer developed). Read section 0 and the 「用户定下的规则」 parts before answering, building or dispatching map work, and name the rules you applied in any helper prompt.
- Country fill colours: `Data/palette/east-asia-colors.json` (CHN #CF6E6E, TWN #6B88BD, ...). Rule: each country's own declared national colour (Wikipedia "National colours"); bordering or facing pairs CIE76 dE >= 15 (`Data/palette/check_palette.py`). Fill by actual administration; official claim lines dashed. First-level division names sit on their capitals, and the capital is drawn.
- The 「App」 rules in `~/Claude/CLAUDE.md` (D212 side-by-side screenshots, full click-through) are for the game remote app `~/Claude/ark-remote`, not for Chizu.
- Prices shown on maps: institutional prices from official sources; everyday prices from the platforms locals actually use, marked 「缺」 when not found (memory cost-data-philosophy).
