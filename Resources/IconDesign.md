# 声之轨正式应用图标

使用 macOS 26 或更新的 SDK 打包时，从 `AppIcon.icon` 编译系统图标。蓝色声波是独立 SVG 图层，底板由系统绘制，避免旧版位图的白底嵌入系统底板。较早的 SDK 使用下述 ICNS 资源。

## 旧版图标

保留扁平版的路径轮廓，以乳白磨砂底座、蓝色半透明标记和细边缘折光增加玻璃感。此方案已选为正式图标。原图为 `AppIcon.png`，通过 `zsh Scripts/build-icon.sh` 生成包含 16–1024 像素尺寸的 `AppIcon.icns`，由应用打包脚本写入应用资源。菜单栏继续使用系统单色扬声器符号。

生成方式：内置 imagegen，基于当前图标编辑。

## 材质编辑提示词

Edit target: the supplied current 声之轨 application icon. Preserve the exact blue geometric routing/soundwave emblem, its path topology, stroke proportions, centered placement, square canvas and rounded-square tile proportions. Change only material and lighting to a restrained contemporary glass treatment. Make the warm-white tile a soft milky frosted-glass slab, gently translucent, with very thin clear refractive edges. Make the blue emblem cobalt-blue translucent glass, shallow relief, subtle inner refraction and a delicate white rim highlight. Keep broad calm surfaces and generous negative space; no obvious glossy gradient band or large specular streak. Minimal depth, modern understated precision, excellent small-icon legibility, straight-on orthographic. Preserve genuine transparent alpha outside the tile and clean the outer edge so it is perfectly smooth without specks. No surrounding scene, no text, no extra objects, no heavy bevels, no lens flare, no bloom, no deep dark backdrop, no thick chrome, no external shadow, no early-2000s gel-icon styling. Deliver one finished macOS icon only.

## 边缘整理提示词

Precise cleanup edit of this supplied application icon. Preserve the emblem's exact blue paths, geometry and position and the milky-white subtle glass materials. Crucial correction: remove EVERY stray white speck, chipped fragment, rough halo and isolated pixel outside the rounded-square tile. Reconstruct the outer silhouette as one mathematically smooth continuous rounded rectangle with immaculate antialiased edges, transparent alpha everywhere outside it. Thin glass rim only INSIDE the silhouette, never protruding. Reduce the blue emblem's specular highlights by 35% for a quieter frosted-glass finish. No additional detail, no text, no shadows outside the tile. The asset must be clean production app-icon art, not distressed or textured.
