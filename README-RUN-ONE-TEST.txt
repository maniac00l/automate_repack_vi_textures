VI REPACK - FIRST ONE-PACK CENSUS

Files:
  RUN-ONE-TEST.ps1   Main PowerShell 7 script
  RUN-ONE-TEST.cmd   Double-click launcher

Install both files in:
  C:\VI\Repack\

FIRST PILOT INPUT:
  Copy the following file from your game installation:
  Game\data\ttdb\graphics\ttdb_graphics.ttpf

Place the copy here:
  C:\VI\Repack\test\ttdb_graphics.ttpf

Then double-click:
  C:\VI\Repack\RUN-ONE-TEST.cmd

On first run, select the GTA VI Game root folder (the folder containing
levels.rpf and the data folder). This path is saved in config for later runs.

WHAT THIS FIRST PASS DOES:
  - SHA256 fingerprints the copied TTPF and makes a separate verified backup.
  - Runs OpenRage TTPF info.
  - Runs Forge9 texture budget reporting.
  - Runs OpenRage BCPack table checking against the test folder.
  - If the copied pack exactly matches a file under Game\data\ttdb, runs
    SixNG bulk extraction and records complete/partial/bcpack_only statuses.
  - Writes a JSON summary, raw tool outputs, and a timestamped log/report folder.

WHAT IT DOES NOT DO:
  - It does not resize textures.
  - It does not rebuild a TTPF.
  - It does not modify or install anything into the game.

This is intentional: the first pass identifies format, mip, decode and BCPack
coverage before we choose an encoder-safe batch. It is a preflight/census, not
the final conversion engine.

Requirements:
  - PowerShell 7 (pwsh.exe)
  - Existing tools at the paths documented in RUN-ONE-TEST.ps1
