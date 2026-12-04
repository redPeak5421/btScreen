# Generates multi-resolution PNG-in-ICO Windows app icon (`windows/assets/btScreen.ico`)
# matching the macOS AppIcon design (`scripts/generate_icon.swift`):
# deep sapphire -> electric blue -> vibrant cyan squircle, dark glass iPhone with glowing
# emerald AssistiveTouch dot, frosted minimalist keyboard silhouette, and Bluetooth rune.

param(
    [string]$OutputPath = "",
    [string]$PngOutputPath = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $RootDir = Split-Path -Parent $ScriptDir
    $OutputPath = Join-Path $RootDir "windows\assets\btScreen.ico"
}

$ParentDir = Split-Path -Parent $OutputPath
if ([string]::IsNullOrWhiteSpace($PngOutputPath)) {
    $PngOutputPath = Join-Path $ParentDir "btScreen-64.png"
}
if (-not (Test-Path $ParentDir)) {
    New-Item -ItemType Directory -Path $ParentDir -Force | Out-Null
}
$PngParentDir = Split-Path -Parent $PngOutputPath
if (-not (Test-Path $PngParentDir)) {
    New-Item -ItemType Directory -Path $PngParentDir -Force | Out-Null
}

Add-Type -AssemblyName System.Drawing

function New-RoundedRectPath {
    param([float]$X, [float]$Y, [float]$W, [float]$H, [float]$R)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Min($R * 2.0, [Math]::Min($W, $H))
    $path.AddArc($X, $Y, $d, $d, 180, 90)
    $path.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $path.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90)
    $path.AddArc($X, $Y + $H - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Render-MasterIcon {
    param([int]$Size = 512)
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)

    $s = [float]($Size / 1024.0)
    $g.ScaleTransform($s, $s)

    # 1. Squircle background tile (centered with crisp margin for Windows taskbar/Explorer)
    $tilePath = New-RoundedRectPath -X 64 -Y 64 -W 896 -H 896 -R 200
    $gradBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        (New-Object System.Drawing.PointF(100, 920)),
        (New-Object System.Drawing.PointF(920, 100)),
        [System.Drawing.Color]::FromArgb(255, 15, 36, 112),
        [System.Drawing.Color]::FromArgb(255, 10, 184, 232)
    )
    $cb = New-Object System.Drawing.Drawing2D.ColorBlend
    $cb.Colors = @(
        [System.Drawing.Color]::FromArgb(255, 15, 36, 112),
        [System.Drawing.Color]::FromArgb(255, 31, 97, 235),
        [System.Drawing.Color]::FromArgb(255, 10, 184, 232)
    )
    $cb.Positions = @(0.0, 0.52, 1.0)
    $gradBrush.InterpolationColors = $cb
    $g.FillPath($gradBrush, $tilePath)

    $g.SetClip($tilePath)

    # Subtle top-left glass glow
    $glowPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    $glowPath.AddEllipse(-180, -180, 920, 920)
    $glowBrush = New-Object System.Drawing.Drawing2D.PathGradientBrush($glowPath)
    $glowBrush.CenterColor = [System.Drawing.Color]::FromArgb(75, 140, 230, 255)
    $glowBrush.SurroundColors = @([System.Drawing.Color]::FromArgb(0, 140, 230, 255))
    $g.FillPath($glowBrush, $glowPath)

    # 2. Dark glass iPhone silhouette (upper-right)
    $phonePath = New-RoundedRectPath -X 545 -Y 184 -W 280 -H 446 -R 56
    $phoneFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(238, 18, 33, 66))
    $g.FillPath($phoneFill, $phonePath)
    $phonePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(228, 255, 255, 255), 16)
    $g.DrawPath($phonePen, $phonePath)

    # Dynamic Island pill
    $islandPath = New-RoundedRectPath -X 637 -Y 214 -W 96 -H 24 -R 12
    $islandBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(70, 255, 255, 255))
    $g.FillPath($islandBrush, $islandPath)

    # Chat bubble bars inside iPhone screen
    $b1 = New-RoundedRectPath -X 584 -Y 286 -W 136 -H 30 -R 15
    $b1Brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(62, 255, 255, 255))
    $g.FillPath($b1Brush, $b1)
    $b2 = New-RoundedRectPath -X 642 -Y 336 -W 140 -H 30 -R 15
    $b2Brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(148, 28, 214, 143))
    $g.FillPath($b2Brush, $b2)

    # Glowing emerald AssistiveTouch pointer dot
    $curGlowPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    $curGlowPath.AddEllipse(632, 396, 136, 136)
    $curGlowBrush = New-Object System.Drawing.Drawing2D.PathGradientBrush($curGlowPath)
    $curGlowBrush.CenterColor = [System.Drawing.Color]::FromArgb(155, 26, 230, 148)
    $curGlowBrush.SurroundColors = @([System.Drawing.Color]::FromArgb(0, 26, 230, 148))
    $g.FillPath($curGlowBrush, $curGlowPath)

    $dotBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(245, 31, 224, 143))
    $dotPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(245, 255, 255, 255), 8)
    $g.FillEllipse($dotBrush, 672, 436, 56, 56)
    $g.DrawEllipse($dotPen, 672, 436, 56, 56)

    # 3. Frosted minimalist keyboard silhouette (lower-left foreground)
    $kbShadowPath = New-RoundedRectPath -X 176 -Y 544 -W 538 -H 294 -R 50
    $kbShadowBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(72, 6, 22, 70))
    $g.FillPath($kbShadowBrush, $kbShadowPath)

    $kbPath = New-RoundedRectPath -X 170 -Y 528 -W 538 -H 294 -R 50
    $kbBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(246, 246, 250, 255))
    $g.FillPath($kbBrush, $kbPath)

    $keyBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(218, 31, 92, 214))
    $accentKeyBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(238, 15, 168, 219))

    $startX = 214.0
    $keyW = 60.0
    $keyH = 52.0
    $gapX = 18.0
    for ($col = 0; $col -lt 6; $col++) {
        $kx = $startX + $col * ($keyW + $gapX)
        $kp1 = New-RoundedRectPath -X $kx -Y 572 -W $keyW -H $keyH -R 14
        $g.FillPath($keyBrush, $kp1)
        $kp1.Dispose()

        $kp2 = New-RoundedRectPath -X $kx -Y 644 -W $keyW -H $keyH -R 14
        if ($col -eq 5) { $g.FillPath($accentKeyBrush, $kp2) } else { $g.FillPath($keyBrush, $kp2) }
        $kp2.Dispose()
    }
    $lm = New-RoundedRectPath -X $startX -Y 716 -W 90 -H 52 -R 14
    $sp = New-RoundedRectPath -X ($startX + 108) -Y 716 -W 234 -H 52 -R 15
    $rm = New-RoundedRectPath -X ($startX + 360) -Y 716 -W 90 -H 52 -R 14
    $g.FillPath($keyBrush, $lm)
    $g.FillPath($accentKeyBrush, $sp)
    $g.FillPath($keyBrush, $rm)

    # 4. Crisp Bluetooth Rune badge (upper-left)
    $btCircleBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(62, 255, 255, 255))
    $btCirclePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(125, 255, 255, 255), 5)
    $g.FillEllipse($btCircleBrush, 255, 232, 168, 168)
    $g.DrawEllipse($btCirclePen, 255, 232, 168, 168)

    $cx = 339.0
    $cy = 316.0
    $runePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(252, 255, 255, 255), 14)
    $runePen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
    $runePen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
    $runePen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
    $pts = [System.Drawing.PointF[]]@(
        (New-Object System.Drawing.PointF(($cx - 28), ($cy - 24))),
        (New-Object System.Drawing.PointF(($cx + 28), ($cy + 24))),
        (New-Object System.Drawing.PointF($cx, ($cy + 50))),
        (New-Object System.Drawing.PointF($cx, ($cy - 50))),
        (New-Object System.Drawing.PointF(($cx + 28), ($cy - 24))),
        (New-Object System.Drawing.PointF(($cx - 28), ($cy + 24)))
    )
    $g.DrawLines($runePen, $pts)

    # 5. Inner specular squircle border highlight
    $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(72, 255, 255, 255), 10)
    $g.DrawPath($borderPen, $tilePath)

    $g.Dispose()
    return $bmp
}

$master = Render-MasterIcon -Size 512
$sizes = @(16, 24, 32, 48, 64, 128, 256)
$pngFrames = New-Object System.Collections.Generic.List[byte[]]

foreach ($sz in $sizes) {
    $resized = New-Object System.Drawing.Bitmap($sz, $sz, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $gr = [System.Drawing.Graphics]::FromImage($resized)
    $gr.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $gr.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $gr.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $gr.DrawImage($master, 0, 0, $sz, $sz)
    $gr.Dispose()

    $ms = New-Object System.IO.MemoryStream
    $resized.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $pngBytes = $ms.ToArray()
    $pngFrames.Add($pngBytes)
    if ($sz -eq 64) {
        [System.IO.File]::WriteAllBytes($PngOutputPath, $pngBytes)
    }
    $ms.Dispose()
    $resized.Dispose()
}
$master.Dispose()

# Assemble standard ICO container with PNG payloads
$fs = [System.IO.File]::Create($OutputPath)
$bw = New-Object System.IO.BinaryWriter($fs)
try {
    $count = $sizes.Count
    # ICONDIR header: reserved=0, type=1 (ICO), count
    $bw.Write([UInt16]0)
    $bw.Write([UInt16]1)
    $bw.Write([UInt16]$count)

    $offset = 6 + (16 * $count)
    for ($i = 0; $i -lt $count; $i++) {
        $sz = $sizes[$i]
        $data = $pngFrames[$i]
        $dimByte = if ($sz -ge 256) { [byte]0 } else { [byte]$sz }
        $bw.Write($dimByte)        # bWidth
        $bw.Write($dimByte)        # bHeight
        $bw.Write([byte]0)         # bColorCount
        $bw.Write([byte]0)         # bReserved
        $bw.Write([UInt16]1)       # wPlanes
        $bw.Write([UInt16]32)      # wBitCount
        $bw.Write([UInt32]$data.Length)
        $bw.Write([UInt32]$offset)
        $offset += $data.Length
    }
    foreach ($data in $pngFrames) {
        $bw.Write($data)
    }
} finally {
    $bw.Dispose()
    $fs.Dispose()
}

$kb = [Math]::Round((Get-Item $OutputPath).Length / 1KB, 1)
$pngKb = [Math]::Round((Get-Item $PngOutputPath).Length / 1KB, 1)
Write-Host "Generated Windows icon: $OutputPath ($kb KB, sizes: $($sizes -join ', '))"
Write-Host "Generated Windows PNG icon: $PngOutputPath ($pngKb KB, 64x64)"
