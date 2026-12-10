# MonitorSwitch

맥미니 서브모니터(C27JG50)를 케이블을 뽑지 않고 소프트웨어로 끊었다 붙이는 개인용 메뉴바 앱.

서브모니터 전원 버튼은 **켜 둔 채로** 두고, 신호만 끊어서 모니터가 스스로 절전 모드에 들어가게 한다.

## 기능

| 동작 | 단축키 | 설명 |
|---|---|---|
| 메인만 쓰기 / 듀얼로 전환 | ⌃⌥⌘M | 서브모니터 연결 해제/복구. 해상도(HiDPI)·위치·주사율을 그대로 되돌림 |
| 지금 화면 끄기 | ⌃⌥⌘L | 두 모니터 신호를 바로 끊음 (`pmset displaysleepnow`). 마우스·키보드를 쓰면 다시 켜짐 |
| 모든 디스플레이 다시 켜기 | ⌃⌥⌘R | 비상 복구 |

- **해상도 – 모니터이름** 메뉴: HiDPI 모드 + 네이티브 해상도 선택. 고른 해상도는 모니터 재연결·잠자기 후에도 자동으로 되돌림
  - 시스템 설정에서 바꾼 해상도도 기억함 (모니터 연결·해제, 잠자기, 앱 시작 직후 8초 동안의 변화는 macOS가 한 것으로 보고 무시)
- **HiDPI 가상 디스플레이** (기본 끔, 예비용): 해상도 2배 가상 디스플레이를 만들고 서브모니터를 그 미러로 씀. HiDPI 설정 파일이 안 먹히는 모니터에 쓰는 방법
  - 미러링이라 스크롤·창 이동이 약간 버벅임 (144fps는 나옴)
  - 메뉴에는 "해상도 – C27JG5x HiDPI"로 보임. 기본값은 2048×1152 HiDPI
  - 앱을 종료하면(또는 앱이 죽으면) 가상 디스플레이가 사라지고 서브모니터는 원래 해상도로 돌아옴
  - 비상 복구(⌃⌥⌘R)를 하면 이 기능도 꺼짐. 메뉴에서 다시 켬
- 서브모니터는 처음 실행할 때 자동으로 지정됨 (메뉴 → 서브모니터 지정에서 변경)
  - 서브가 꺼진 상태에서 다른 모니터로 바꾸면 이전 서브를 다시 켜고 듀얼 모드로 돌아감
  - 주 디스플레이는 서브로 지정할 수 없음
- 앱을 종료하면 꺼둔 모니터를 다시 켬. 다음에 실행하면 마지막 모드를 이어감
- 켜진 모니터가 하나뿐이면 끄지 않음
- 메뉴 → "로그인 시 자동 실행"

## HiDPI 설정 파일 (디스플레이 오버라이드)

macOS가 HiDPI 해상도를 주지 않는 모니터(C27 등)는, HiDPI 해상도 목록을 담은 오버라이드 파일을
`/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<제조사>/DisplayProductID-<제품>`에 넣으면
미러링 없이 2048×1152 HiDPI @144Hz 같은 해상도를 그대로 쓸 수 있다 (Apple Silicon에서 동작 확인).

- **자동**: HiDPI가 없는 모니터가 연결되면 앱이 설치할지 물어봄. 메뉴에도 "⚠︎ HiDPI 설정 설치… – 모니터이름"이 뜸
  - 설치 → macOS 관리자 암호 창 → 모니터를 잠깐 껐다 켬 → 네이티브의 0.8배 HiDPI(2560×1440 모니터면 2048×1152)로 맞춤
  - 파일은 모니터의 네이티브 해상도로 만듦 (2560×1440 모니터면 HiDPI 2304~1280)
- 같은 모니터라도 입력 포트(HDMI/DP)마다 제품 ID가 달라서, 포트를 바꾸면 한 번 더 물어볼 수 있음
- CLI: `MonitorSwitch install-hidpi [id]` (설치·적용), `MonitorSwitch hidpi-plist [id]` (설치 없이 내용만 출력)
- 되돌리려면 그 파일을 지우고 모니터를 다시 연결

## 빌드 / 설치

```bash
./build.sh            # build/MonitorSwitch.app
./build.sh install    # ~/Applications 에 설치하고 실행
```

Xcode 없이 Command Line Tools(swiftc)만 있으면 된다.

## 비상 복구 (메뉴바가 안 보일 때)

```bash
~/Applications/MonitorSwitch.app/Contents/MacOS/MonitorSwitch enable-all
```

재부팅하거나 케이블을 다시 꽂아도 복구된다.

## CLI (테스트용)

`MonitorSwitch list | modes | off | on | test | enable-all | hidpi-plist [id] | install-hidpi [id]`

## 참고

- 비공개 API(`SLSConfigureDisplayEnabled`)를 쓰기 때문에 macOS 업데이트 후 동작하지 않을 수 있음. 이때 메뉴에 경고가 표시됨
- 가상 디스플레이도 비공개 API(`CGVirtualDisplay`)라 macOS 업데이트 후 동작하지 않을 수 있음. 이때는 메뉴에서 HiDPI 가상 디스플레이를 끄면 원래대로 씀
- 미러링 중에는 실제 서브모니터가 활성 목록에서 빠지고 가상 디스플레이가 대신 보임 (`MonitorSwitch list`에서 서브가 active=false, "… HiDPI"가 active=true)
