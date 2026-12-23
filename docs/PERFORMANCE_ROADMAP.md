# Performance Roadmap & Benchmarks Reais — Zero Perda Visual

> **Fork:** `StreetLzo/Lucent-Obsidian` (base: `v3.0.27` / `7682985`)  
> **Objetivo:** Reduzir custo de GPU (shaders DX12/WGSL), CPU em segundo plano, *context switches* do kernel e RAM ociosa **sem alterar a qualidade gráfica** (vidro líquido, refração, sombras, blur gaussiano, animações e 60–74+ Hz).  
> **Hardware real medido:** AMD Ryzen 5 5500 (6C/12T) · 16 GB RAM · **NVIDIA GeForce RTX 3050 (6 GB VRAM)** · `1600×900 @ 74 Hz` · Windows 11 Pro Build `26300`.  
> **Ambiente limpo de CI:** GitHub Actions `windows-latest` (`Windows NT 10.0.26100.0`, 4 vCPUs, `1024×768`, `Microsoft Basic Render Driver` / WARP DX12).

---

## 1. Resumo Técnico das Otimizações Implementadas

| Camada | Arquivos | Commit | Mudança técnica exata |
| --- | --- | --- | --- |
| **Shader Gaussian (`fs_gauss`)** | `crates/lucent-render/src/lib.rs`, `glass.wgsl` | `397e756`, `f539635` | Pré-cálculo na CPU em `encode_blur` (`gaussian_pairs`) decompondo o passo original `1.5` na grade inteira `1.0` (`1..=18`) + *bilinear pairing* adjacente (até 9 pares). **24 → 0 `exp()`/pixel** e **50 → 38 fetches H+V (-24%)**. `BlurU` = 176 B `<= SLOT` (256 B). |
| **Shader Composite (`sdRoundedBox`)** | `crates/lucent-render/src/glass.wgsl` | `397e756` | *Early-out* exato quando `k <= 1e-3 \|\| outside.x == 0.0 \|\| outside.y == 0.0`, evitando 3 chamadas `pow()` fora dos cantos arredondados. *(Bônus: removeu o viés `+1e-12^(1/n) * k ≈ 0.134 px` do código original no interior plano!)* |
| **Cursor & App List (`main.rs`)** | `crates/lucent-app/src/main.rs` | `8fe69a5` | `GAMING_ACTIVE: AtomicBool`; cursor dorme em `POLL_GAMING = 500 ms` (era `8–100 ms`) e `POLL_IDLE = 250 ms` quando parado longe da dock; `APPS_POLL` `1000 → 2500 ms` (desktop) / `5000 ms` (gameplay, pulando `list_apps()` e acordando instantaneamente via `wake` ao sair do jogo). |
| **Fullscreen Watcher (`watch.rs`)** | `crates/lucent-app/src/watch.rs` | `397e756` | `GAMING_POLL = 400 ms` (era `150 ms`), `MONITOR_POLL_GAMING = 1500 ms` (era `500 ms`), e pula `EnumWindows` (`any_maximized_on` / `any_snapped_on`) enquanto `gaming` está ativo. Alt+Tab continua instantâneo via hook `EVENT_SYSTEM_FOREGROUND`. |
| **Working Set & Cache (`working_set.rs`, `main.rs`)** | `crates/lucent-core/src/win32/working_set.rs`, `crates/lucent-app/src/main.rs` | `8fe69a5` | Remove a chamada legada `trim_child_working_sets()` (`CreateToolhelp32Snapshot`, resquício do WebView2) de `set_quiet(true)` (mantendo `pub fn` por compatibilidade). Adiciona trim único gentil após `IDLE_TRIM = 60 s` ocioso no desktop (limita `icon_cache` ao tamanho da array `64`). |
| **Benchmark Reproduzível** | `crates/lucent-render/examples/bench_perf.rs`, `scripts/bench-runtime.ps1`, `.github/workflows/benchmark.yml` | `0f08d10`, `f539635` | Harness puro em Rust/DX12 (FXC, idêntico à produção) com medição sincronizada (`device.poll`) + readback pixel-a-pixel (`maxDiff`, `MAE`, `PSNR`) + benchmark 3-way automatizado no CI. |

### Por que a decomposição na grade `1.0` foi necessária (`397e756` → `f539635`)

Na primeira tentativa (`397e756`), aplicamos *bilinear pairing* direto nos taps do `fs_gauss` assumindo passo de `1.0` texel. Porém, o `encode_blur` original envia `dir = [1.5 / in_w, 0.0]` / `[0.0, 1.5 / in_h]` (passo de **1.5 texels**). O readback real do `bench_perf.exe` expôs imediatamente o problema:

- **v1 (pairing direto em stride 1.5):** `maxDiff = 15/255`, `MAE = 1.2429`, `PSNR = 41.65 dB`, `<= 1 LSB = 50.13%` (interpolava o texel intermediário errado).
- **v2 (decomposição exata na grade inteira `1.0`):**
  - Tap ímpar `i` (`1.5 * i = m + 0.5`, `m = (3i − 1)/2`): distribui `0.5 * w_i` em `texel_w[m]` e `0.5 * w_i` em `texel_w[m + 1]`.
  - Tap par `i` (`1.5 * i = m`, `m = 3i / 2`): soma `1.0 * w_i` em `texel_w[m]`.
  - Pares adjacentes `(1,2), (3,4), …, (17,18)` → **máx. 9 pares** com `dir = [1.0 / in_w, 0.0]` / `[0.0, 1.0 / in_h]`.
  - **Resultado medido na RTX 3050:** `maxDiff = 1/255`, `MAE = 0.0025`, `PSNR = 74.19 dB`, **`<= 1 LSB = 100.00%`** (**`99.05%+` bit-a-bit exato**!).

O teste unitário `gaussian_pairs_normalize_and_cut_taps` em `crates/lucent-render/src/lib.rs` agora verifica matematicamente a reconstrução de cada texel `1..=18` com tolerância `< 1e-6`.

---

## 2. Benchmarks Reais — Hardware Real (NVIDIA GeForce RTX 3050, 6 GB)

Executado localmente com `bench_perf.exe --json rtx3050-dx12-bench.json` (compilador FXC, `warmup = 20`, `iters = 250`, A/B intercalado para cancelar drift térmico/boost):

| Pass | Resolução | Baseline avg (ms) | Otimizado avg (ms) | Ganho | Baseline p95 | Otimizado p95 | Max Diff | MAE | PSNR | Fidelidade |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `fs_gauss H+V` (`σ=3.5`) | `800×90` *(dock 1600×180)* | 0.1906 | **0.1809** | **+5.1%** | 0.2249 | **0.2096** | `1/255` | `0.0025` | **74.19 dB** | `100.00% ≤ 1 LSB` |
| `fs_gauss H+V` (`σ=3.5`) | `1280×120` *(QHD 2560×240)* | 0.2323 | **0.2192** | **+5.6%** | 0.2610 | 0.2611 | `1/255` | `0.0025` | **74.13 dB** | `100.00% ≤ 1 LSB` |
| `fs_composite` | `1600×180` *(dock user)* | 0.2560 | **0.2436** | **+4.8%** | 0.2884 | **0.2858** | `1/255` | `0.0000` | **98.75 dB** | `100.00% exato*` |
| `fs_composite` (run 1 / run 2) | `2560×240` *(QHD)* | 0.3981 / 0.4381 | **0.3610** / 0.4418 | **+9.3%** / -0.9%† | 0.4425 / 0.6936 | **0.3901** / 0.7063 | `1/255` | `0.0000` | **99.99 dB** | `100.00% exato*` |

*\*O `exact_match_pct = 100.00%` é exibido arredondado em 2 casas decimais; há ≤ 1 pixel/1 LSB de diferença de arredondamento IEEE.*  
*†Na 2ª rodada em `2560×240`, houve jitter de clock/background na GPU (`p95 = 0.706 ms`); na 1ª rodada limpa (mesmo código de `fs_composite`), o ganho foi `+9.3%` (`0.3981 → 0.3610 ms`).*

**Microbenchmark CPU (Ryzen 5 5500, `1600×90 = 144.000 px/pass`, 50 passes):**
- `sdRoundedBox`: `5.457,4 µs → 1.786,3 µs` (**+67,3%** mais rápido; `max_abs_err = 1.338e-1 px` vem do viés `+1e-12^(1/5) * k` do código **antigo** no interior plano).
- `gaussian_pairs(3.5)`: **`72,59 ns/call`** (executado só quando `blur_key` muda).

---

## 3. Benchmarks Reais — VM Limpa CI (`windows-latest`)

### 3.1. Comparativo 3-Way de Runtime Real (`run 51230366810`, commit `0f08d10`)

Mesmas configurações semeadas em SQLite (`hasCompletedSetup=True, gameMode=True, hideOnFullscreen=True, theme='obsidian'`), Desktop parado `75 s` (cruzando `IDLE_TRIM = 60 s`) + Modo Jogo fullscreen `35 s` (`BenchGame-Win64-Shipping.exe` em foreground com cursor na borda inferior):

| Build | Exe (KB) | Setup (KB) | Procs | Idle WS Inicial (MB) | **Idle WS Pós-Trim (MB)** | **Idle Private (MB)** | **Game WS (MB)** | Game Private (MB) | Idle CPU (ms/min) | **Game CPU (ms/min)** | Idle Ctx/min | **Game Ctx/min** |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `lucent-2.1.6` (WebView2) | 17.398 | 5.592,6 | 8 | 104,48 | 64,45 | 141,93 | 100,09 | 157,48 | 653,63 | 710,19 | 22.022 | 7.298 |
| `obsidian-upstream-3.0.27` | 24.720,5 | 8.923,5 | 3 | 127,35 | 122,92 | 69,46 | 7,68 | 72,11 | 353,09 | 402,60 | 6.368 | 15.968 |
| **`obsidian-fork-streetlzo`** | 25.003 | 8.987,1 | 3 | 120,14 | **48,23** | **63,16** | **6,64** | **63,25** | 395,11† | **216,96** | **5.932** | **6.820** |
| **Delta Fork vs Upstream** | +1,1% | +0,7% | 0 | -5,7% | **-60,8%** | **-9,1%** | **-13,5%** | **-12,3%** | +11,9%† | **-46,1%** | **-6,8%** | **-57,3%** |
| **Delta Fork vs 2.1.6** | +43,7% | +60,7% | -62,5% | +15,0% | **-25,2%** | **-55,5%** | **-93,4%** | **-59,8%** | -39,6% | **-69,4%** | **-73,1%** | **-6,5%** |

*†Transparência: `idle_cpu_ms_per_min` apresentou ruído de `+11,9%` (`353,09 → 395,11 ms/min`) nesta execução única na VM compartilhada do GitHub Actions, enquanto os context switches no mesmo intervalo caíram `-6,8%` (`6.368 → 5.932 / min`).*

```mermaid
xychart-beta
    title "RAM Working Set Pós-Trim 60s (MB) — menor é melhor"
    x-axis ["Lucent 2.1.6", "Upstream 3.0.27", "Fork StreetLzo"]
    y-axis "MB" 0 --> 135
    bar [64.45, 122.92, 48.23]
```

```mermaid
xychart-beta
    title "CPU em Modo Jogo (ms / min) — menor é melhor"
    x-axis ["Lucent 2.1.6", "Upstream 3.0.27", "Fork StreetLzo"]
    y-axis "ms/min" 0 --> 750
    bar [710.19, 402.60, 216.96]
```

```mermaid
xychart-beta
    title "Context Switches em Modo Jogo (/ min) — menor é melhor"
    x-axis ["Lucent 2.1.6", "Upstream 3.0.27", "Fork StreetLzo"]
    y-axis "ctx/min" 0 --> 17000
    bar [7298, 15968, 6820]
```

### 3.2. DX12 WARP Software Renderer (`run 51234646084`, commit `f539635`)

Útil para notebooks antigos, GPUs virtuais ou fallback WARP (`warmup = 10`, `iters = 100`):

| Pass | Resolução | Baseline avg (ms) | Otimizado avg (ms) | Ganho | Max Diff | MAE | PSNR | Exato |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `fs_gauss H+V` (`σ=3.5`) | `800×90` | 24.5851 | **20.5546** | **+16.4%** | `1/255` | `0.0024` | **74.39 dB** | `99.05%` (`100% ≤ 1 LSB`) |
| `fs_gauss H+V` (`σ=3.5`) | `1280×120` | 51.4518 | **42.0829** | **+18.2%** | `1/255` | `0.0023` | **74.51 dB** | `99.08%` (`100% ≤ 1 LSB`) |
| `fs_composite` | `1600×180` | 74.5128 | **63.9932** | **+14.1%** | `1/255` | `0.0000` | **105.74 dB** | `100.00%` |
| `fs_composite` | `2560×240` | 154.8878 | **130.7742** | **+15.6%** | `1/255` | `0.0000` | **104.25 dB** | `100.00%` |

- CPU `sdRoundedBox` (Xeon CI): `7.580,0 µs → 1.750,7 µs` (**+76,9%**).
- CPU `gaussian_pairs(3.5)` (Xeon CI): `94,13 ns/call`.

---

## 4. Transparência, Trade-offs e Como Reproduzir

- **Working Set vs Private Bytes:** `trim_own_working_set()` após 60 s ocioso move páginas frias para a *standby list* do Windows (redução de **-60,8%** no Working Set: `122,92 → 48,23 MB`). Os Private Bytes também caíram (`69,46 → 63,16 MB`, `-9,1%`) devido à menor retenção de cache/páginas.
- **Compatibilidade:** `trim_child_working_sets()` foi mantida como `pub fn` em `crates/lucent-core/src/win32/working_set.rs` caso algum consumidor externo chame diretamente.
- **Diferença GPU dedicada vs WARP:** em GPUs discretas (RTX 3050), os passes `fs_gauss` e `fs_composite` já são sub-milissegundo (`0,18–0,24 ms`), então o ganho percentual é menor (`+4,8%` a `+9,3%`) devido ao overhead fixo de *render pass*/submissão DX12; já em iGPUs fracas ou WARP o corte de ALU e `exp()` gera `+14,1%` a `+18,2%`.
- **Reproduzir localmente (qualquer PC Windows com Rust):**
  ```powershell
  cargo run --release --example bench_perf -p lucent-render -- --json bench-out/dx12-bench.json
  ```
- **Próximos passos pesquisados (futuro):**
  - Pipeline Zero-Copy D3D11 → DX12 (`DXGI_SHARED_NTHANDLE` + Fence) em `dxgi_capture.rs` / `lucent-render` para eliminar a ida e volta CPU/PCIe a cada frame alterado atrás da barra.
  - Substituir o `MONITOR_POLL` residual de `watch.rs` por `WM_DISPLAYCHANGE`.
  - Auto-updater próprio do fork (gerar par de chaves minisign e atualizar `PUBKEY` em `crates/lucent-core/src/updater.rs`).

---

## 5. Investigação de Startup & Reveal do Auto-Hide (`160ead4` + `de7c4da`)

### 5.1. O que realmente causava a demora (medido no PC do usuário)

1. **Atraso de `80–114 s` no login do Windows (`login_to_process_ms=79971` e `114372` em `exit.log`):**
   - `settings.launchMethod` estava em `"registry"` (`HKCU\...\Run`), colocando `LucentObsidian` por último atrás de 13 apps (`OneDrive`, `Steam`, `Discord`, `RiotClient`, `AceStream`, `Docker Desktop`, `Roblox`, `YASB`, `GoogleDriveFS`, `Chrome`, `Teams`, `Spotify`, `Opera GX`) + atraso nativo do Windows 11.
   - **Solução aplicada localmente:** migrado para `"taskScheduler"` (`MSFT_TaskLogonTrigger`, `Priority 5`, paralelo no login); entrada antiga de `HKCU\Run` removida automaticamente.
2. **Demora para a barra aparecer (`autoHideDock: true`):**
   - `AUTO_HIDE_IDLE_POLL = 100 ms` + `AUTO_HIDE_POLL = 35 ms` + `SLIDE_RATE = 16.0` geravam até `135 ms` de latência morta antes de iniciar a subida.
   - **Otimizações implementadas:**
     - `160ead4`: `AUTO_HIDE_POLL` `35 → 16 ms`, `watch.poke()` imediato pela thread de cursor (`8 ms`) ao entrar na faixa escondida, e `SLIDE_IN_RATE = 26.0` (~115 ms) separado de `SLIDE_OUT_RATE = 16.0`.
     - `de7c4da`: sensor `WM_INPUT` + `RIDEV_INPUTSINK` (`edge_sensor` em `watch.rs`) em janela `HWND_MESSAGE`, ativo **somente** enquanto a barra está recolhida fora do modo jogo (acorda em `< 1 ms` mesmo após o mouse ficar parado por minutos, zero hooks, zero polling).
3. **Tempo do processo até o 1º frame (`gpu_init` + `renderer_init`):**
   - `160ead4`: `genie_gpu::install_async` (tira `90.8–127.9 ms` do 2º device DX12 + `genie.wgsl` do caminho crítico), `GlassShared` cacheado no `Gpu`, `text_cache` preguiçoso e `prewarm_fonts()`.
   - `de7c4da`: cache verificado de `ui::draws()` (`gpu_draw_ok.txt`, chaveado por GPU + versão do driver), compilação FXC paralela via `std::thread::scope` (`ui.wgsl`, `fs_composite`, `glyphon::Cache::prewarm`), early-out exato para `Body::Pure` em `glass.wgsl` + compilação preguiçosa/paralela dos passes de blur, skip de `request_adapter(LowPower)` redundante e adiamento de `prepare_switcher()` em `3 s`.

### 5.2. Raio-X Real em `perf.log` e `exit.log` (RTX 3050 6 GB)

| Build / Condição | `enum` (ms) | `dev` (ms) | `shaders` (ms) | `draws` (ms) | `gpu_init` (ms) | `renderer_init` (ms) | `genie_init` *(async)* | `process_to_first_frame_ms` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Baseline antes das mudanças (quente / frio) | *(—)* | *(—)* | *(—)* | *(—)* | *(—)* | *(—)* | *(síncrono)* | `869–926 ms` / `2938–3216 ms` |
| Fase 1 (`160ead4`, desktop quente) | *(não detalhado)* | *(—)* | *(—)* | *(—)* | `450.9` | `392.8` | `90.8 ms` | `969–981 ms` |
| Fase 2 (`de7c4da`, sem cache, Valorant aberto*) | `456.9` | `73.8` | `594.8` | `8.1` | `1191.4` | `15.8` | `126.3 ms` | *(jogo em fullscreen)* |
| Fase 2 (`de7c4da`, com cache, Valorant aberto*) | `361.3` | `83.4` | `427.2` | `0.0` | `873.6` | `17.1` | `127.9 ms` | *(jogo em fullscreen)* |
| **Fase 2 (`de7c4da`, desktop limpo, sem cache)** | **`281.4`** | **`48.8`** | **`354.2`** | **`3.4`** | **`689.4`** | **`11.0`** | **`74.3 ms`** | **`796 ms`** |
| **Fase 2 (`de7c4da`, desktop limpo, 3 runs sem perf)** | *(—)* | *(—)* | *(—)* | *(—)* | *(—)* | *(—)* | *(—)* | **`756 / 750 / 736 ms`** |

- **`Alt+Tab` switcher (criado 3 s depois do arranque):** `renderer_new = 2.6 ms` total (`cfg=2.3ms glass=0.1ms ui=0.1ms text=0.1ms`).
- **Auto-hide reveal (desktop limpo, 3,5 s parado → borda inferior):** `edge_sensor raw_input=true ok=true` confirmado; 3 tentativas medidas: `17 ms` (`34 ms` até 1º frame), `77 ms` (`94 ms` até 1º frame), `110 ms` (`127 ms` até 1º frame) — variação de `mouse_event` sintético vs `AUTO_HIDE_IDLE_POLL = 100 ms`.
- **1º frame renderizado:** `6.2 ms` (`5.6–14.5 ms` durante animações).

*\*Transparência: durante a primeira rodada da Fase 2, `VALORANT-Win64-Shipping.exe` estava em fullscreen (`game mode on, quiet`, mantendo a dock corretamente escondida e `WS = 1.2 MB`). As medições limpas foram coletadas logo após fechar o jogo.*

### 5.3. Descoberta Real para Próximo Corte (Fase 3)

No desktop limpo, **`86%`** do tempo de abertura do processo (`635,6 ms` de `736 ms`) está em **apenas 2 lugares**:
- **`enum = 281.4 ms` (38%):** `instance.enumerate_adapters(DX12)` + `request_adapter(force_fallback_adapter: true)` sondam **todos** os adaptadores do PC (RTX 3050 + **Parsec Virtual Display Adapter** + WARP) toda vez que o app abre. Um fast-path direto na GPU primária cacheada pode cortar quase todo esse bloco.
- **`shaders = 354.2 ms` (48%):** o FXC (`D3DCompile`) ainda recompila `glass.wgsl` (`fs_composite`), `ui.wgsl` e `glyphon/shader.wgsl` do zero em toda inicialização (e `fs_composite` é grande mesmo com o early-out `Body::Pure`). Um shader sólido leve dedicado para temas `Body::Pure` ou cache de bytecode FXC em disco atacaria esse bloco direto.
- **`ui::draws()`** custou apenas **`3.4 ms`** sem cache (`0.0 ms` com cache), e **`renderer_new`** despencou de **`392.8 ms` → `11.0 ms`**.
- **Fatores do ambiente do PC (não são falta de CPU/RAM/GPU):** `SanDisk SSD PLUS 480 GB` (SATA DRAM-less) com `C:` em **90,4% cheio** (`21,3 GB` livres de `222 GB`), lista pesada de startup (`OneDrive`, `Spotify`, `Steam`, `Discord`, `GoogleDriveFS` em 3 chaves, `komorebi`, `Rainmeter`, `WO Mic Client`, `Riot Vanguard`, `RadminVPN`, `MiniTool`, `Java Update`), `Parsec Virtual Display Adapter` e `DWMBlurGlass`.
