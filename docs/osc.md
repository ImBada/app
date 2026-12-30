# OSC

VJDeck은 OSC 메시지를 두 가지 방식으로 받습니다.

- **학습한 주소**: 매핑 모드에서 컨트롤을 클릭한 뒤 컨트롤러를 움직이면 그 컨트롤러가 보내는 주소가 지정됩니다. 덱·Master Output·브라우저·이펙트 모두 이 방식으로 매핑할 수 있습니다. 사용법은 [README](../README.md)의 "MIDI·OSC·키보드 매핑"을 참고하세요.
- **이펙트 고정 주소**: 학습하지 않아도 아래 주소로 보내면 바로 이펙트를 조작합니다. 스크립트, TouchDesigner, Max 같은 도구에서 쓰기 좋습니다.

OSC 수신은 설정의 **Mapping → OSC Input**에서 **Receive OSC**를 켜야 동작합니다. 기본 UDP 포트는 8000입니다.

## 이펙트 고정 주소

```
/deck{1-4}/fx/{kind-id}[-{n}]/{control}
/mini{1-8}/fx/{kind-id}[-{n}]/{control}
/master/fx/{kind-id}[-{n}]/{control}
```

| 부분 | 뜻 |
|---|---|
| `deck1`–`deck4`, `mini1`–`mini8`, `master` | 어느 체인인지. `mini1`은 미니덱 M1입니다. 열려 있지 않은 덱이나 미니덱으로 보낸 메시지는 아무 일도 하지 않습니다. |
| `{kind-id}` | 이펙트 종류. 아래 표의 kind ID입니다. 예: `blur`, `rgb-shift` |
| `-{n}` | 같은 종류가 체인에 둘 이상일 때 위에서 n번째. 첫 번째는 붙이지 않고, 두 번째부터 `blur-2`, `blur-3`처럼 씁니다. 이펙트 창의 행 제목("Blur 2")과 같습니다. `blur-1`이나 `blur-02`는 잘못된 주소입니다. |
| `{control}` | `on`, `mix`, 또는 아래 표의 파라미터 ID. XY 파라미터는 `position/x`, `position/y`로 한 축씩 보낼 수도 있습니다. |

예시:

```
/deck1/fx/blur/radius 0.5        Deck 1 첫 번째 Blur의 반경을 범위 가운데로
/deck1/fx/blur/on 1              켜기 (0이면 끄기)
/deck1/fx/blur/on                인자 없음(impulse): 켜짐과 꺼짐을 바꿈
/deck1/fx/blur-2/mix 0.25        두 번째 Blur의 Mix를 25%로
/deck2/fx/transform/position 0.2 0.8   Transform 위치 X와 Y를 함께
/deck2/fx/transform/position/x 0.4     X만
/mini1/fx/blur/on 1              미니덱 M1의 첫 번째 Blur 켜기
/master/fx/rgb-shift/distance 1  Master의 RGB Shift 거리를 최대로
```

이펙트는 "그 체인에서 n번째 Blur"로 찾습니다. 체인 순서를 바꿔도 Blur가 하나뿐이면 같은 Blur가 움직이고, 이펙트를 지웠다가 다시 추가해도 같은 주소로 움직입니다. 같은 종류 둘의 순서를 서로 바꾸면 `blur`와 `blur-2`가 가리키는 이펙트도 바뀝니다. 그 이펙트가 체인에 없으면 아무 일도 하지 않습니다.

### 값

값은 첫 번째 숫자 인자를 씁니다(int, float, double, bool 모두). 0–1을 벗어난 값은 끝값으로 맞춥니다.

| 컨트롤 | 값 |
|---|---|
| `mix`, 슬라이더 | 0–1을 그 범위에 그대로 매핑합니다. 덱 페이더 OSC와 같습니다. |
| 정수 슬라이더 | 범위에 매핑한 뒤 가장 가까운 정수로 맞춥니다. |
| 선택(드롭다운) | 선택지를 0–1에 고르게 놓고 가장 가까운 것을 고릅니다. 선택지가 3개면 0, 0.5, 1입니다. 인자가 없으면 다음 선택지로 넘어갑니다. |
| `on`, 켜기·끄기 파라미터 | 0.5 이상이면 켜고, 미만이면 끕니다(1과 0을 보내면 됩니다). 인자가 없으면(impulse) 켜짐과 꺼짐을 바꿉니다. |
| XY | 축마다 0–1입니다. 파라미터 주소 하나에 인자 2개(X, Y)를 보내거나 `/x`, `/y` 하위 주소로 하나씩 보냅니다. 인자가 하나뿐이면 무시합니다. |
| 색 | 매핑하지 않습니다. |

고정 주소는 값을 그대로 정하므로 Toggle·Hold 모드가 없습니다. 누르는 동안만 켜는 Hold는 학습한 매핑에서 고를 수 있습니다. 드롭다운도 학습한 OSC 매핑은 기본(Position)으로 값의 위치에 따라 고르고, 설정의 **Mapping → FX**에서 **Step**으로 바꾸면 푸시 버튼(누름 1, 뗌 0)을 누를 때마다 다음 선택지로 넘깁니다.

### 박자·소리 자동화

```
/deck1/fx/blur/radius/auto/on 1          Radius가 박자에 맞춰 움직이게 (0이면 멈춤)
/deck1/fx/blur/radius/auto/every 0.25    주기: ½·1·2·Bar·4 Bars 중 위치로 고름 (0.25면 1박)
/deck1/fx/blur/radius/auto/depth 0.6     깊이: 범위의 60%
/deck1/fx/blur/radius/auto/fall 0        소리에 반응할 때 내려오는 속도: Fast
/deck2/fx/transform/position/x/auto/on   인자 없음(impulse): 켜짐과 꺼짐을 바꿈
/deck1/fx/blur/on/auto/on 1              Blur가 16칸 패턴대로 켜지고 꺼지게
/deck1/fx/tile/mirror/auto/every 0       Mirror 패턴의 한 칸을 ¼박으로
/deck1/fx/strobe/speed/auto/on 1         Strobe를 Hz 대신 박에 맞춰 번쩍이게
```

컨트롤 주소 뒤에 `/auto/on`, `/auto/every`, `/auto/fall`, `/auto/depth`를 붙이면 그 컨트롤의 자동화(이펙트 창의 ∿ 모드)를 바꿉니다. `mix`, 슬라이더, XY의 `/x`·`/y`는 박자 모양대로 움직이거나 소리(Low·Mid·High·All)의 크기만큼 움직이고, 켜기·끄기(`on`)와 체크박스는 16칸 패턴대로, 드롭다운은 다음이나 무작위 옵션으로 바뀝니다. Strobe·Glitch·Time Glitch·Wave Warp의 `speed`와 Echo의 `interval`은 움직이는 대신 값을 박으로 정합니다. 색과 Time Glitch의 `delay`는 움직이지 않습니다.

| 설정 | 값 |
|---|---|
| `on` | 0.5 이상이면 켜고 미만이면 멈춥니다. 인자가 없으면 바꿉니다. 자동화가 없던 컨트롤을 켜면 1박마다 Pulse, 깊이 50%로 시작합니다. 멈춰도 모양·방향·주기·Fall·깊이는 남습니다. |
| `every` | 0–1을 ½, 1, 2, Bar, 4 Bars에 고르게 놓고 가장 가까운 것을 고릅니다. 인자가 없으면 다음 주기로 넘어가고 4 Bars 다음은 ½입니다. 소리에 반응할 때는 쓰이지 않습니다. |
| `fall` | 0–1을 Fast, Medium, Slow에 고르게 놓고 가장 가까운 것을 고릅니다. 소리에 반응하는 컨트롤이 큰 소리 뒤에 내려오는 속도입니다. 인자가 없으면 다음 속도로 넘어가고 Slow 다음은 Fast입니다. |
| `depth` | 0–1, 컨트롤 범위 중 움직이는 비율입니다. 인자가 없으면 무시합니다. |

자동화가 없던 컨트롤에 `every`, `fall`, `depth`만 보내면 멈춘 상태로 설정만 만들어 둡니다. 박자 모양(직접 그린 것도), 움직이는 방향, 소리 대역, 어느 덱이나 마이크(Mic)의 소리를 들을지는 이펙트 창에서 고릅니다.

켜기·끄기, 체크박스, 드롭다운은 다음이 다릅니다.

- `on`: 패턴이 없던 컨트롤을 켜면 켜기·끄기와 체크박스는 한 칸씩 번갈아 켠 1박 패턴으로, 드롭다운은 Bar마다 다음 옵션으로 시작합니다.
- `every`: 0–1을 ¼, ½, 1, Bar에 고르게 놓고 고릅니다. 켜기·끄기와 체크박스에서는 한 칸의 길이입니다.
- `fall`, `depth`: 없습니다. 보내면 잘못된 주소로 보고 무시합니다.
- 칸, 다음·무작위는 이펙트 창에서 고릅니다.
- 이펙트의 켜기·끄기 패턴은 이펙트가 켜져 있을 때만 돕니다. `/deck1/fx/blur/on 0`을 보내면 패턴이 걸려 있어도 꺼집니다.
- 체크박스에 값을 보내면 기준값이 바뀌고, 켜진 칸은 그 반대가 됩니다. 드롭다운에 값을 보내면 그 옵션이 바로 나오고 거기서부터 이어 갑니다.

박으로 정하는 시간 값(Strobe·Glitch·Time Glitch·Wave Warp의 `speed`, Echo의 `interval`)은 다음이 다릅니다.

- `on`: 켜면 Hz나 ms 값 대신 BPM Clock의 박을 따릅니다. 처음 켜면 1박, Echo는 ¼박으로 시작합니다. 끄면 원래 값으로 돌아가고 고른 박은 남습니다.
- `every`: 0–1을 아래 박에 고르게 놓고 고릅니다. 인자가 없으면 다음 박으로 넘어갑니다.
  - Strobe·Glitch·Time Glitch: ¼, ½, 1, 2, Bar
  - Wave Warp: ½, 1, 2, Bar, 4 Bars
  - Echo: ⅛, ¼, ½, 1
- `fall`, `depth`: 없습니다. 보내면 잘못된 주소로 보고 무시합니다.
- 켜져 있을 때 `speed`나 `interval`에 값을 보내면 껐을 때 돌아갈 값이 바뀝니다. Wave Warp는 0보다 작으면 박에 맞출 때도 거꾸로 움직입니다.

### 프리셋 불러오기

```
/deck{1-4}/fx/preset "Wash"
/mini{1-8}/fx/preset "Wash"
/master/fx/preset "Wash"
```

이름이 "Wash"인 프리셋을 그 체인에 불러옵니다. 이펙트 창의 **Presets** 메뉴에서 고른 것과 같습니다. 인자는 문자열(또는 symbol) 하나이고, 이름은 프리셋 이름처럼 앞뒤 공백, 대소문자, 유니코드 정규화를 무시하고 비교합니다(`" wash "`도 "Wash"를 불러옵니다). 숫자 인자나 인자 없는 메시지는 무시합니다. 그런 이름의 프리셋이 없으면 아무 일도 하지 않고, 주소와 이름마다 한 번만 로그에 `[OSC] Effects: ignored /deck1/fx/preset "…"`를 남깁니다. 이펙트 종류에는 `preset`이라는 kind ID가 없으므로 이 주소는 이펙트 컨트롤 주소와 겹치지 않습니다.

이름 대신 버튼 하나로 불러오려면 학습한 매핑을 쓰세요. 매핑 모드에서 **Presets** 메뉴의 프리셋을 고르고 노트, CC 버튼, 키, OSC 푸시 버튼을 누르면 됩니다. 이 매핑은 프리셋을 ID로 기억하므로 프리셋 이름을 바꿔도 계속 동작하고, 프리셋을 지우면 함께 지워집니다.

### Quantize가 켜져 있을 때

BPM Clock 창의 **Q**가 Beat나 Bar이면 이펙트의 `on`과 `preset`은 받은 즉시가 아니라 다음 박이나 다음 마디의 첫 박에 실행됩니다. 나머지 주소는 그대로 바로 반영됩니다.

- 기다리는 동안 `on`에 지금 상태와 같은 값을 보내면 취소되고, 기다리는 값과 같은 값을 다시 보내면 그대로 기다립니다. 인자 없는 메시지는 기다리는 중이면 취소합니다.
- 기다리는 동안 `preset`에 다른 이름을 보내면 그 프리셋으로 바뀌고, 같은 이름을 다시 보내면 그대로 기다립니다.

### 우선순위와 잘못된 주소

- 학습한 매핑이 같은 주소를 쓰면 그 매핑이 우선입니다. 예를 들어 `/deck1/fx/blur/on`을 덱 1의 재생 버튼에 학습시키면 그 주소는 더 이상 Blur를 켜고 끄지 않습니다. OFF인 Dashboard 프로파일의 매핑은 없는 것으로 봅니다.
- Dashboard 창의 노브·페이더·버튼에는 고정 주소가 없습니다. 창의 링크 버튼으로 원하는 주소를 학습시키거나, 편집 중에 빈 칸을 누르고 그 주소로 보내 컨트롤을 만드세요. 노브와 페이더는 0–1 값을 받고, 버튼은 다른 버튼 매핑처럼 0보다 크면 누름, 0이면 뗌입니다.
- 매핑 모드에서 대상이 입력을 기다리는 동안에는 실행하지 않습니다. 대상을 클릭한 뒤 새로 들어온 주소는 그 대상에 학습됩니다.
- `/deck{n}/fx/`, `/mini{n}/fx/`, `/master/fx/`로 시작하지만 이펙트 컨트롤을 가리키지 않는 주소(없는 덱, 없는 종류나 파라미터, 색 파라미터, `blur-1` 등)는 무시하고, 주소마다 한 번만 로그에 `[OSC] Effects: ignored …`를 남깁니다.
- 여러 메시지가 한 프레임 안에 들어오면 값은 모두 반영되지만 체인은 한 프레임에 한 번만 갱신됩니다.

### 주소표

모든 이펙트는 `on`과 `mix`를 받습니다. 값 열은 0과 1을 보냈을 때 이펙트 창에 표시되는 값입니다.

| 이펙트 | kind ID | 컨트롤 주소 끝 | 이름 | 값 |
|---|---|---|---|---|
| Color Adjust | `color-adjust` | `brightness` | Brightness | 0 → -1.00, 1 → 1.00 |
|  |  | `contrast` | Contrast | 0 → 0.00, 1 → 2.00 |
|  |  | `saturation` | Saturation | 0 → 0.00, 1 → 2.00 |
|  |  | `gamma` | Gamma | 0 → 0.10, 1 → 4.00 |
|  |  | `hue` | Hue rotation | 0 → -180°, 1 → 180° |
| Duotone | `duotone` | `shadows` | Shadows | 매핑하지 않음 (색) |
|  |  | `highlights` | Highlights | 매핑하지 않음 (색) |
| Invert | `invert` | `channel` | Channel | 선택: 0 RGB, 1 Luma only |
| Posterize | `posterize` | `levels` | Levels | 0 → 2, 1 → 16 (정수) |
| Luma Key | `luma-key` | `threshold` | Threshold | 0 → 0.00, 1 → 1.00 |
|  |  | `softness` | Softness | 0 → 0.00, 1 → 1.00 |
|  |  | `invert` | Invert | 켜기·끄기 |
| Chroma Key | `chroma-key` | `keyColor` | Key Color | 매핑하지 않음 (색) |
|  |  | `tolerance` | Tolerance | 0 → 0.00, 1 → 1.00 |
|  |  | `softness` | Softness | 0 → 0.00, 1 → 1.00 |
|  |  | `spill` | Spill | 0 → 0%, 1 → 100% |
|  |  | `invert` | Invert | 켜기·끄기 |
|  |  | `matte` | Show Matte | 켜기·끄기 |
| Transform | `transform` | `position`, `position/x`, `position/y` | Position | 0–1 (X는 왼쪽→오른쪽, Y는 위→아래) |
|  |  | `scale` | Scale | 0 → 0.10, 1 → 4.00 |
|  |  | `rotation` | Rotation | 0 → -180°, 1 → 180° |
| Crop | `crop` | `left` | Left | 0 → 0%, 1 → 100% |
|  |  | `right` | Right | 0 → 0%, 1 → 100% |
|  |  | `top` | Top | 0 → 0%, 1 → 100% |
|  |  | `bottom` | Bottom | 0 → 0%, 1 → 100% |
| Mirror | `mirror` | `mode` | Mode | 선택: 0 Left → Right, 0.5 Top → Bottom, 1 Quad |
| Kaleidoscope | `kaleidoscope` | `segments` | Segments | 0 → 2, 1 → 16 (정수) |
|  |  | `angle` | Angle | 0 → -180°, 1 → 180° |
|  |  | `center`, `center/x`, `center/y` | Center | 0–1 (X는 왼쪽→오른쪽, Y는 위→아래) |
| Tile | `tile` | `columns` | Columns | 0 → 1, 1 → 16 (정수) |
|  |  | `rows` | Rows | 0 → 1, 1 → 16 (정수) |
|  |  | `mirror` | Mirror | 켜기·끄기 |
| Wave Warp | `wave-warp` | `amount` | Amount | 0 → 0.00, 1 → 0.25 |
|  |  | `frequency` | Frequency | 0 → 0.50, 1 → 20.00 |
|  |  | `speed` | Speed | 0 → -5.00, 1 → 5.00 |
|  |  | `direction` | Direction | 선택: 0 Horizontal, 1 Vertical |
| Displace | `displace` | `source` | Source | 선택: 0 Deck 1, 0.33 Deck 2, 0.67 Deck 3, 1 Deck 4 |
|  |  | `amount` | Amount | 0 → 0%, 1 → 50% |
|  |  | `mode` | Mode | 선택: 0 Luma, 1 Red/Green |
|  |  | `angle` | Angle | 0 → -180°, 1 → 180° |
| Pixelate | `pixelate` | `size` | Block size | 0 → 0.00, 1 → 0.25 |
| ASCII Art | `ascii-art` | `size` | Cell size | 0 → 0.5%, 1 → 10.0% |
|  |  | `characters` | Characters | 선택: 0 Standard, 0.5 Blocks, 1 Binary |
|  |  | `color` | Color | 선택: 0 Original, 0.5 White, 1 Green |
|  |  | `background` | Background | 0 → 0%, 1 → 100% |
|  |  | `invert` | Invert | 켜기·끄기 |
| Halftone | `halftone` | `size` | Dot size | 0 → 0.5%, 1 → 10.0% |
|  |  | `angle` | Angle | 0 → 0°, 1 → 180° |
|  |  | `shape` | Shape | 선택: 0 Circle, 0.5 Line, 1 Square |
|  |  | `mode` | Mode | 선택: 0 Mono, 0.5 CMYK, 1 RGB |
|  |  | `softness` | Softness | 0 → 0.00, 1 → 1.00 |
| Blur | `blur` | `radius` | Radius | 0 → 0.0%, 1 → 10.0% |
| Glow | `glow` | `threshold` | Threshold | 0 → 0.00, 1 → 1.00 |
|  |  | `intensity` | Intensity | 0 → 0.00, 1 → 5.00 |
|  |  | `radius` | Radius | 0 → 0.2%, 1 → 10.0% |
| Edge Detect | `edge-detect` | `strength` | Strength | 0 → 0.00, 1 → 8.00 |
|  |  | `color` | Line color | 매핑하지 않음 (색) |
| RGB Shift | `rgb-shift` | `distance` | Distance | 0 → 0.0%, 1 → 5.0% |
|  |  | `angle` | Angle | 0 → -180°, 1 → 180° |
| Glitch | `glitch` | `amount` | Amount | 0 → 0.00, 1 → 1.00 |
|  |  | `block` | Block size | 0 → 1%, 1 → 25% |
|  |  | `speed` | Speed | 0 → 0.0 Hz, 1 → 30.0 Hz |
| Time Glitch | `time-glitch` | `mode` | Mode | 선택: 0 RGB, 1 Block |
|  |  | `delay` | Max delay | 0 → 50 ms, 1 → 1000 ms |
|  |  | `block` | Block size | 0 → 2%, 1 → 50% |
|  |  | `speed` | Speed | 0 → 0.0 Hz, 1 → 30.0 Hz |
| VHS | `vhs` | `scanlines` | Scanlines | 0 → 0.00, 1 → 1.00 |
|  |  | `noise` | Noise | 0 → 0.00, 1 → 1.00 |
|  |  | `wobble` | Wobble | 0 → 0.00, 1 → 1.00 |
|  |  | `bleed` | Color bleed | 0 → 0.00, 1 → 1.00 |
| Feedback | `feedback` | `amount` | Amount | 0 → 0.00, 1 → 1.00 |
|  |  | `zoom` | Zoom | 0 → -10.0%, 1 → 10.0% |
|  |  | `rotation` | Rotation | 0 → -10.0°, 1 → 10.0° |
| Echo | `echo` | `interval` | Interval | 0 → 20 ms, 1 → 500 ms |
|  |  | `count` | Echoes | 0 → 1, 1 → 8 (정수) |
|  |  | `decay` | Decay | 0 → 0.00, 1 → 1.00 |
|  |  | `mode` | Mode | 선택: 0 Average, 1 Lighten |
| Strobe | `strobe` | `speed` | Speed | 0 → 0.0 Hz, 1 → 30.0 Hz |
|  |  | `color` | Color | 매핑하지 않음 (색) |
| Countdown | `countdown` | `length` | Length | 0 → 3 s, 1 → 60 s (정수) |
|  |  | `bigFrom` | Big from | 0 → 1, 1 → 20 (정수) |
|  |  | `text` | Text | 매핑하지 않음 (글자) |
|  |  | `font` | Font | 매핑하지 않음 (폰트) |
|  |  | `color` | Color | 매핑하지 않음 (색) |
|  |  | `celebration` | Celebration | 켜기·끄기 |
|  |  | `dim` | Background dim | 0 → 0%, 1 → 100% |
| Clock | `clock` | `font` | Font | 매핑하지 않음 (폰트) |
|  |  | `center`, `center/x`, `center/y` | Center | 0–1 (X는 왼쪽→오른쪽, Y는 위→아래) |
|  |  | `size` | Size | 0 → 3%, 1 → 80% |
|  |  | `format` | Format | 선택: 0 24-hour, 1 12-hour |
|  |  | `seconds` | Seconds | 켜기·끄기 |
|  |  | `milliseconds` | Milliseconds | 선택: 0 Off, 0.33 1 digit, 0.67 2 digits, 1 3 digits (Seconds가 켜져 있을 때만 보임) |
|  |  | `color` | Color | 매핑하지 않음 (색) |
|  |  | `glow` | Glow | 0 → 0%, 1 → 100% |
|  |  | `dim` | Background dim | 0 → 0%, 1 → 100% |
| Time Left | `time-left` | `until` | Until | 매핑하지 않음 (시각) |
|  |  | `font` | Font | 매핑하지 않음 (폰트) |
|  |  | `center`, `center/x`, `center/y` | Center | 0–1 (X는 왼쪽→오른쪽, Y는 위→아래) |
|  |  | `size` | Size | 0 → 3%, 1 → 80% |
|  |  | `minus` | Minus sign | 켜기·끄기 |
|  |  | `milliseconds` | Milliseconds | 선택: 0 Off, 0.33 1 digit, 0.67 2 digits, 1 3 digits |
|  |  | `color` | Color | 매핑하지 않음 (색) |
|  |  | `glow` | Glow | 0 → 0%, 1 → 100% |
|  |  | `dim` | Background dim | 0 → 0%, 1 → 100% |
| Title | `title` | `text` | Text | 매핑하지 않음 (글자) |
|  |  | `font` | Font | 매핑하지 않음 (폰트) |
|  |  | `center`, `center/x`, `center/y` | Center | 0–1 (X는 왼쪽→오른쪽, Y는 위→아래) |
|  |  | `size` | Size | 0 → 3%, 1 → 80% |
|  |  | `color` | Color | 매핑하지 않음 (색) |
|  |  | `outline` | Outline | 0 → 0%, 1 → 100% |
|  |  | `outlineColor` | Outline color | 매핑하지 않음 (색) |
|  |  | `glow` | Glow | 0 → 0%, 1 → 100% |
|  |  | `dim` | Background dim | 0 → 0%, 1 → 100% |
| Browser Source | `browser-source` | `page` | Page | 매핑하지 않음 (주소) |
|  |  | `pageSize` | Page size | 매핑하지 않음 (페이지 크기) |
|  |  | `place`, `place/x`, `place/y` | Place | 0–1 (X는 왼쪽→오른쪽, Y는 위→아래) |
|  |  | `size` | Size | 0 → 5%, 1 → 200% |
|  |  | `transparent` | Transparent | 켜기·끄기 |
|  |  | `scrollBars` | Scroll bars | 켜기·끄기 |
|  |  | `css` | Custom CSS | 매핑하지 않음 (CSS) |
|  |  | `sound` | Sound | 켜기·끄기 |
|  |  | `turningOn` | Turning on | 선택: 0 Keep running, 1 Reload page |
