# -----------------------------------------------------
# MATRIX PS1 — CLEAN, TESTED, UTF‑8 SAFE VERSION
# -----------------------------------------------------

# Force UTF-8 to avoid Unicode corruption
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Clear-Host

# -----------------------------
# TYPEWRITER FUNCTION
# -----------------------------
function TypeWriter {
    param(
        [string]$Text,
        [int]$Delay = 50,
        [string]$Color = "Green"
    )

    foreach ($char in $Text.ToCharArray()) {
        Write-Host -NoNewline $char -ForegroundColor $Color
        Start-Sleep -Milliseconds $Delay
    }
    Write-Host ""
}

# -----------------------------
# MASTER LOOP — RUN FOREVER
# -----------------------------
while ($true) {

    Clear-Host

    # -----------------------------
    # WAKE UP, NEO INTRO
    # -----------------------------
    Start-Sleep -Milliseconds 800
    TypeWriter "Wake up, Neo..." 120
    Start-Sleep -Seconds 2

    TypeWriter "The Matrix has you..." 110
    Start-Sleep -Seconds 2

    TypeWriter "Follow the white rabbit." 110
    Start-Sleep -Seconds 2

    TypeWriter "Knock, knock, Steve." 110
    Start-Sleep -Seconds 2

    Clear-Host

    # -----------------------------
    # MATRIX BANNER (COLOUR CYCLE)
    # -----------------------------
    $banner = @(
        " __  __       _        _            ",
        "|  \/  | __ _| |_ _ __(_)_ __   ___ ",
        "| |\/| |/ _` | __| '__| | '_ \ / _ \",
        "| |  | | (_| | |_| |  | | | | |  __/",
        "|_|  |_|\__,_|\__|_|  |_|_| |_|\___|",
        "       MATRIX EDITION               "
    )

    $colors = @("Red","Yellow","Green","Cyan","Blue","Magenta","White")

    foreach ($line in $banner) {
        foreach ($c in $colors) {
            Write-Host "`r$line" -ForegroundColor $c -NoNewline
            Start-Sleep -Milliseconds 60
        }
        Write-Host ""
    }

    Start-Sleep -Milliseconds 300

    # -----------------------------
    # BOOT LINES
    # -----------------------------
    TypeWriter "Initializing Matrix renderer..." 25
    TypeWriter "Generating glyph stream..." 25
    TypeWriter "Calibrating rain density..." 25

    Start-Sleep -Milliseconds 400

    # -----------------------------
    # PROGRESS BAR
    # -----------------------------
    Write-Host ""
    Write-Host "Loading Matrix Simulation..." -ForegroundColor Cyan
    for ($i = 1; $i -le 100; $i++) {
        $bar = "#" * ($i / 2)
        $space = " " * (50 - ($i / 2))
        Write-Host ("`r[$bar$space] $i%") -NoNewline -ForegroundColor DarkGreen
        Start-Sleep -Milliseconds (10 + (Get-Random -Minimum 5 -Maximum 35))
    }

    Write-Host ""
    Write-Host "Renderer Loaded." -ForegroundColor Green
    Start-Sleep -Milliseconds 600

    Clear-Host

    # -----------------------------
    # MATRIX RAIN ENGINE
    # -----------------------------
    $width  = (Get-Host).UI.RawUI.WindowSize.Width
    $height = (Get-Host).UI.RawUI.WindowSize.Height

    # Safe UTF‑8 glyph set
    $chars = @(
        "0","1","2","3","4","5","6","7","8","9",
        "ア","カ","サ","タ","ナ","ハ","マ","ヤ","ラ","ワ",
        "@","#","$","%","&","*","+","=","§","µ"
    )

    # Initialize column Y positions
    $columns = for ($i = 0; $i -lt $width; $i++) {
        Get-Random -Minimum 0 -Maximum $height
    }

    try {
        while ($true) {

            for ($x = 0; $x -lt $width; $x++) {

                $y = $columns[$x]
                $char = $chars | Get-Random

                try {
                    [Console]::SetCursorPosition($x, $y)
                    Write-Host $char -NoNewline -ForegroundColor Green
                } catch {}

                $columns[$x] = if ($y -ge $height) {
                    Get-Random -Minimum 0 -Maximum 10
                } else {
                    $y + 1
                }
            }

            Start-Sleep -Milliseconds 40
        }

    }
    catch {
        # CTRL+C returns here
        Clear-Host
        Write-Host "Reloading Matrix Simulation..." -ForegroundColor Cyan
        Start-Sleep -Seconds 1
    }
}