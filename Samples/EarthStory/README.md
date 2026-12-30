# 지구 연대기 · EarthStory

지구가 생기던 무렵부터 **2026년 12월 29일**까지, 지구본을 돌리며 여덟 시대의 이야기 48편을 탐험하는 한국어 Swiftal 샘플입니다. 각 이야기에는 큰 변화, 작은 단서, 두 가지 선택지의 퀴즈가 있습니다. 사건을 고르면 가까운 연대의 지형이 펼쳐집니다. **지형 탐험**에서 159개 시점의 대륙과 산맥, 바다, 빙상을 살펴보세요. 지형과 삽화, 이야기, 퀴즈는 인터넷 연결 없이도 동작합니다.

## 실행

Windows x64에서는 Swift for Windows, Visual Studio C++ 빌드 도구와 Windows SDK가 필요합니다. macOS에서는 Swift 6을 지원하는 Xcode가 필요합니다. 저장소 루트에서 실행하세요.

```sh
swift run -c release EarthStory
```

판게아에서 시작해 대서양이 열리고 인도가 북상하는 과정을 따라가려면 아래 명령을 실행하세요. `--play`를 빼면 재생을 멈춘 채 시작하고 `--follow`를 빼면 같은 위치의 지형 변화를 볼 수 있습니다.

```sh
swift run -c release EarthStory --terrain --play --follow
```

Windows에서 실행 파일을 다른 폴더로 옮길 때는 같은 빌드에서 나온 `Swiftal_EarthStory.bundle` 폴더를 실행 파일 옆에 함께 복사하세요. 빌드 엔진에 따라 리소스 폴더 이름이 `Swiftal_EarthStory.resources`일 수도 있습니다. Swift 런타임도 필요합니다.

Mac에서 [EarthStory.xcodeproj](EarthStory.xcodeproj)를 열고 **EarthStoryApp** 스킴을 선택하면 macOS 14, iOS/iPadOS 17, tvOS 17, visionOS 1 이상을 대상으로 빌드할 수 있습니다. 실제 기기에 배포할 때는 자신의 서명 팀과 앱 식별자를 선택하세요. 프로젝트가 저장소 루트의 Swiftal 패키지를 참조하므로 폴더 구조를 유지해야 합니다.

지구본 텍스처는 Intel Mac과 Apple Silicon의 차이를 고려해 [Metal이 장치에 맞는 기본 저장 모드를 선택](https://developer.apple.com/documentation/metal/setting-resource-storage-modes)하도록 합니다.

## 추천 여행

1. 지구 탄생 장면에서 뜨거운 지구본을 누르면 지구의 나이를 재는 데 쓰인 운석이 나타납니다. **시간 점프**로 칙술루브 충돌의 흔적과 비교해 보세요.
2. **생명의 모험**에서 **사건 목록**을 열고 ‘눈이 다섯 개인 동물’을 고르세요. **미시 · 작은 단서**를 눌러 오파비니아의 눈을 직접 세어 보세요.
3. **사람과 마을**의 루시에서 **시간 점프**를 누르면 1969년 달에 찍힌 발자국으로 이동합니다.
4. **끝**을 누르면 2026년 12월 29일 서울의 달이 나옵니다. 여기서 다시 달이 탄생하던 시기로 건너갈 수 있습니다.

| 하고 싶은 일 | 조작 |
| --- | --- |
| 대륙 이동 | **지형 탐험**을 누르고 판게아나 빙하기를 골라 보세요. **지형 재생**을 누르면 지도 사이의 대륙과 해안선이 연속해서 움직입니다. **이야기로**를 누르면 읽던 장면으로 돌아갑니다. |
| 재생 속도 | **1×**를 누르면 2×, 0.5×, 1× 순으로 바뀝니다. 1배에서는 한 구간이 0.8초입니다. **60 fps**를 눌러 초당 30프레임과 60프레임 중 상한을 고릅니다. 재생 시간은 같습니다. |
| 자동 시점 | **자동 시점**을 켜면 지구본이 주요 변화가 보이는 방향으로 회전합니다. 직접 돌리거나 지역 보기 버튼을 누르면 자동 이동이 풀립니다. |
| 중간 지형 | 지형 연표를 끌거나 재생 도중 **일시 정지**를 누르세요. **현재 비교** 후 **당시 지형**으로 돌아오면 멈춘 시점에서 이어 볼 수 있습니다. |
| 같은 좌표 비교 | **현재 비교**를 누르면 방향과 확대율을 유지한 채 지금의 지형이 표시됩니다. **당시 지형**으로 돌아갈 수 있습니다. |
| 위치 탐색 | 지구본을 드래그하고 핀을 선택하세요. 겹쳐서 표시되지 않는 사건은 목록에서 찾을 수 있습니다. |
| 확대와 복귀 | +와 − 버튼을 사용하세요. 넓은 화면에서는 휠, 지원하는 트랙패드에서는 핀치로도 확대합니다. **위치 복귀**로 선택 지점에 돌아갑니다. |
| 시기 선택 | 시대 버튼이나 연표를 누르고, 연표를 끌거나 처음·이전·다음·끝으로 이동하세요. 주사위는 아직 방문하지 않은 사건을 우선 선택합니다. |
| 큰 흐름과 작은 단서 비교 | 두 탭 또는 선택한 황금색 핀을 눌러 전환합니다. 살펴보는 생물이나 물건은 확대 삽화로 표시합니다. |
| 별 모으기 | 단서를 참고해 다시 도전할 수 있습니다. 사건마다 별 하나를 모으며, 방문 기록과 별은 현재 창이 열려 있는 동안 유지됩니다. |
| 자동 여행 | 큰 흐름과 작은 단서를 10초씩 보여주고 마지막에서 멈춥니다. 조작 중에는 자동 여행을 멈춥니다. 마지막 단서에서 재생을 누르면 첫 장면으로 돌아갑니다. |
| 작은 화면 | 위아래로 스크롤하거나 아래쪽 **지구본**과 **본문**으로 이동하세요. |
| 키보드와 리모컨 | Tab과 Shift+Tab으로 컨트롤을 찾고 Enter/Space로 선택합니다. 연표에 포커스를 두고 방향키로 한 사건씩 이동합니다. Apple TV에서는 리모컨으로 표시된 버튼에 포커스를 옮기고 선택합니다. |

## 지도를 읽는 법

- 사건을 고르면 **가장 가까운 시점의 지도**가 열립니다. 이야기의 날짜와 지구본 위의 지도 연대를 따로 표시합니다. 예를 들어 약 2억 5,200만 년 전의 이야기는 2억 5천만 년 전 판게아에서 시작합니다. 최근 1,250년은 현재 지형을 공유합니다. 시대별 국경이나 도시의 매립·간척은 그리지 않습니다.
- **상상도**에서 초기 지구의 지형과 뜨거운 암석의 분포는 설명을 위한 그림입니다. **대륙 경계 추정**은 판 운동 모형의 대륙 지각 위치에 예시 지형을 더한 장면입니다. 눈덩이 지구의 푸른 얼음도 예시입니다. 이 두 유형에는 현대 장소의 핀이나 수치 고도를 표시하지 않습니다.
- **고지형 복원**에서는 연대별 고도와 수심을 읽습니다. 닐피나, 버지스 셰일, 서머싯, 시베리아, 바이에른, 칙술루브, 하다르의 현재 좌표를 지도 연대에 맞게 판과 함께 회전했습니다. 황금색 핀이 추정 위치를 나타냅니다. **현재 비교**에서 **위치 복귀**를 누르면 지금의 발견지·관측 장소로 이동합니다.
- **해안선 추정**은 30만 년 전 해수면을 적용한 모식도입니다. **빙상·지형 복원**에서는 땅과 얼음의 높이, 해수면과 지반 변형이 함께 바뀝니다. 이 시기의 유적은 현재 좌표에 표시합니다.
- **지형 탐험**에서 자동 시점을 끄고 연표를 끌면 방향과 배율이 유지됩니다. 중앙 원으로 같은 위도·경도의 지형을 비교하세요. 판에 붙어 이동하는 지점을 추적하는 기능은 아닙니다. 시대 버튼과 **위치 복귀**는 추천 방향으로 이동합니다. 출처가 바뀌는 구간에서는 복원 방법이나 해상도 차이도 보일 수 있습니다.
- 얕은 바다는 청록색, 깊은 바다는 짙은 파란색입니다. 높은 땅은 갈색, 얼음과 눈은 희게 보입니다. 땅의 색과 식생, 극지의 눈, 조명은 설명을 위한 표현입니다. 지형 수치는 압축 격자에서 보간한 근삿값입니다. 빙상 수치는 얼음 윗면의 해발 높이입니다.
- 사건 연표는 사건별로, 지형 연표는 지도별로 같은 간격을 씁니다. 지질 연대와 선사시대의 수치는 추정값이며, 가설과 해석은 본문에 구분해 표시했습니다.
- ‘지구 역사를 1년으로 줄이면’은 약 45억 4천만 년을 365일에 대응시킨 비유입니다. 남은 시간이 1분 미만이면 초, 1초 미만이면 밀리초로 표시합니다. 최근 사례의 정밀한 연대 측정값으로 읽지 마세요.
- 마지막 장면은 [미 해군천문대의 2026년 달 위상표](https://aa.usno.navy.mil/calculated/moon/phases?year=2026)에서 세계시로 12월 24일 01시 28분인 보름과 30일 18시 59분인 하현을 한국 시각으로 바꿔 구성했습니다. 서울의 실제 기상 상태나 관측 성공을 전제하지 않습니다. 일식과 달 삽화는 원리를 보여주는 그림입니다.

## 구현과 검증

[Globe.swift](Sources/Globe.swift)는 직교 투영을 사용해 화면의 각 픽셀을 지표면 좌표로 되돌립니다. 핀을 그리거나 선택할 때 같은 카메라와 가림 규칙을 씁니다. [GlobeTexture.swift](Sources/GlobeTexture.swift)는 지도 연대나 카메라, 크기가 바뀔 때 지형을 갱신하고 창마다 최대 세 개의 텍스처 이름을 순환합니다. [Relief.swift](Sources/Relief.swift)는 지형 격자를 읽어 고도, 수심과 빙상을 그립니다. [Paleogeography.swift](Sources/Paleogeography.swift)는 시대별 설명과 판 이동 좌표를 담습니다. [Journey.swift](Sources/Journey.swift)가 재생과 정답, 이동 상태를 관리합니다. [Moments.swift](Sources/Moments.swift)에 이야기와 위치가 있습니다.

### 대륙과 지형이 움직이는 방식

[Drift.swift](Sources/Drift.swift)와 [Globe.shader](Resources/Globe.shader)는 지표의 같은 위치에서 과거와 다음 시점의 지도 좌표를 구합니다. [판별 회전 자료](https://www.gplates.org/docs/pygplates/sample-code/pygplates_calculate_velocities_by_plate_id)로 계산한 동쪽·북쪽 이동량을 구의 접선 방향으로 바꾸고 대원을 따라 두 지도에 있는 지점을 찾습니다. 두 위치에서 지형 높이와 기울기를 읽어 바다가 들어오는 위치와 산맥의 음영을 매 프레임 다시 계산합니다.

- 지형 지도 159장 사이에는 158개 구간이 있습니다. 133개 구간에 판 운동을 적용합니다. 판 경계의 급격한 차이는 주변 격자와 섞고 한 구간의 큰 회전은 오래된 모형에서 24도, 이후 모형에서 8도로 제한합니다.
- 빙상 자료가 있는 18개 구간에는 얼음 경계까지의 부호 있는 거리를 보간합니다. 초기 지구와 서로 다른 복원 모형이 만나는 7개 구간은 높이와 표면을 이어 줍니다. 지도 사이의 모습은 시각적 추정입니다. 한 구간이 나타내는 실제 시간은 시대별로 다릅니다.
- Windows는 Direct3D 11 픽셀 셰이더를, Apple은 Metal 계산 커널을 사용합니다. 장면이 바뀌어도 같은 격자를 다시 쓸 수 있고, 프레임마다 카메라와 진행률을 전달합니다. 셰이더를 준비할 수 없으면 CPU로 그립니다.
- Windows는 고해상도 타이머와 화면 동기화를, Apple은 창의 [디스플레이 링크](https://developer.apple.com/documentation/quartzcore/cadisplaylink/preferredframeraterange)를 사용합니다. 화면에 표시되는 실제 속도는 장치와 부하, 절전 설정에 따라 달라집니다. Apple에서 **동작 줄이기**를 켜면 자동 시점과 중간 움직임을 생략하고 1배에서 2.5초마다 다음 지도를 보여줍니다.

### 실행 검사

```sh
swift test --filter EarthStoryTests
swift test -c release
swift run -c release EarthStory --smoke-test
```

마지막 명령은 Windows와 macOS용 오프스크린 검사입니다. 핀 선택, 드래그, 확대, 연표, 지형 재생과 현재 비교, 시간 점프, 자동 여행, 일시정지, 여덟 시대의 이야기와 퀴즈를 실행합니다. 이미지 검토가 필요하면 `EARTH_FRAMES`를 쓰기 가능한 기존 폴더로 지정하세요. `EARTH_TERRAIN_FRAMES`에 폴더를 지정하면 추천 지역을 따라 지형 159장도 차례대로 검사하고 저장합니다. 약 650MiB의 공간이 추가로 필요합니다. Windows의 출력은 위에서 아래로 이어지는 BGRA8 픽셀입니다.

Windows에서 `swift run -c release EarthStory --benchmark`를 실행하면 자동 시점으로 판게아부터 재생합니다. 첫 화면 뒤 1.5초는 준비 시간으로 제외합니다. 이후 10초간 실제 창에서 성공한 Present 호출 수와 프레임 간격을 측정하고, 지원되는 드라이버에서는 [DXGI 표시 통계](https://learn.microsoft.com/en-us/windows/desktop/api/DXGI/ns-dxgi-dxgi_frame_statistics)도 함께 출력합니다. `EARTH_SECONDS`로 측정 시간을, `EARTH_SIZE=1080p`로 창 크기를 변경할 수 있습니다. 결과는 해당 환경에서의 관측치입니다.

같은 Windows 실행 파일에 `--record`를 전달하면 고정된 시간 간격으로 렌더링한 1280×840 BGRA8 화면을 표준 출력으로 전송합니다. FFmpeg가 설치된 경우 아래 명령을 명령 프롬프트(cmd.exe)에서 실행할 수 있습니다. 인코딩 소요 시간은 실시간 재생 성능과 별개입니다.

```bat
.build\out\Products\Release-windows-x86_64\EarthStory.exe --record | ffmpeg -f rawvideo -pixel_format bgra -video_size 1280x840 -framerate 60 -i pipe:0 -an -c:v libx264 -crf 16 -pix_fmt yuv420p -movflags +faststart EarthStory.mp4
```

`--benchmark`와 `--record`에 공통으로 적용되는 환경 변수는 `EARTH_AGE`(시작 연대, 현재로부터 몇 년 전), `EARTH_CAMERA=fixed`(시점 고정), `EARTH_SPEED=2`(2배속), `EARTH_FPS=30`(30fps)입니다. 30fps로 저장할 때는 FFmpeg의 `-framerate`도 30으로 설정하세요.

[로드맵의 Orbit 시나리오](../../ROADMAP.md)에 맞춰 Apple 기기에서는 다음을 추가로 확인하세요.

- iPhone과 iPad에서 터치로 회전하고, 다른 사건을 선택하고, 자동 여행을 시작한 뒤 멈춥니다. 화면 회전 뒤에도 같은 사건과 별이 남는지 확인합니다.
- Apple TV에서 리모컨으로 목록을 열어 다른 시대로 이동한 뒤 재생과 일시정지를 선택합니다.
- Vision Pro의 2D 창에서 간접 입력으로 퀴즈와 사건 목록을 열고, 창의 크기를 바꿔 봅니다.
- 지형 탐험에서 연표를 끌고 현재와 비교한 다음 이야기로 돌아갑니다. 기존 시점과 확대 배율이 유지되는지 확인합니다.
- 재생 중 백그라운드에 들어갔다 돌아와 이야기가 여러 개 건너뛰지 않는지, 일시정지 상태에서는 멈춰 있는지 확인합니다.

## 오프라인 지형 자료

[NOAA ETOPO5 고도·수심 자료](https://www.ngdc.noaa.gov/mgg/global/relief/ETOPO5/TOPO/ETOPO5/ETOPO5.txt)와 [Natural Earth의 공개 지리 자료](https://www.naturalearthdata.com/about/terms-of-use/) 중 1:50,000,000 육지와 호수 경계를 사용했습니다. [Relief.bin](Resources/Relief.bin)은 경도 −180도, 위도 90도 쪽부터 동쪽으로 한 줄씩 저장한 2880 × 1440 크기의 8비트 격자입니다. 128 이상은 육지이며 고도와 수심은 제곱근으로 압축했습니다. 색, 빛, 대기는 지형을 알아보기 위한 표현입니다.

이미 포함된 파일을 다시 만들려면 아래 세 자료를 저장소 루트의 `.build/earth-data`에 지정된 이름으로 저장하고 Node.js로 `node Samples/EarthStory/Tools/terrain.mjs`를 실행하세요. 지형을 다시 만들 때만 네트워크와 Node.js가 필요합니다.

| 저장할 파일 | 원본 |
| --- | --- |
| `elevation.dat` | [NOAA ETOPO5.DAT, 빅 엔디언](https://www.ngdc.noaa.gov/mgg/global/relief/ETOPO5/TOPO/ETOPO5/ETOPO5.DAT) |
| `land.geojson` | [Natural Earth 50m land](https://raw.githubusercontent.com/nvkelso/natural-earth-vector/ca96624a56bd078437bca8184e78163e5039ad19/geojson/ne_50m_land.geojson) |
| `lakes.geojson` | [Natural Earth 50m lakes](https://raw.githubusercontent.com/nvkelso/natural-earth-vector/ca96624a56bd078437bca8184e78163e5039ad19/geojson/ne_50m_lakes.geojson) |

### 과거 지형의 출처와 재생성

[지도 출처와 이용 조건](Resources/MapCredits.txt)을 앱에 함께 넣었습니다. 아래 네 원자료의 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 출처 표시는 재배포할 때도 유지하세요.

| 지도 | 사용한 자료와 변환 |
| --- | --- |
| 45억 4천만~23억 3천만 년 전, 5장 | 구면상의 절차적 잡음으로 초기 지각과 마그마, 바다를 그렸습니다. [초기 지르콘과 물에 관한 NASA 해설](https://science.nasa.gov/earth/earth-observatory/ancient-crystals-suggest-earlier-ocean/)을 참고하세요. |
| 18억~5억 8천만 년 전, 27장 | [Cao 외, 2024](https://doi.org/10.5281/zenodo.13628813)의 대륙 지각 경계를 회전하고 예시 지형을 더했습니다. [연구 논문](https://doi.org/10.1016/j.gsf.2024.101922)과 [눈덩이 지구 해설](https://www.climate.gov/news-features/climate-qa/whats-coldest-earths-ever-been)도 볼 수 있습니다. |
| 5억 4천만~500만 년 전, 108장 | [Scotese & Wright, 2018, PALEOMAP PaleoDEMs v2](https://doi.org/10.5281/zenodo.5460860)의 6각분 격자를 평활화하여 0.5도 간격으로 저장했습니다. [Kocsis & Scotese의 PaleoMAP PaleoCoastlines v7.3](https://doi.org/10.5281/zenodo.7994000)에 포함된 v19o_r1c 판 모형으로 일곱 지점의 좌표를 계산했습니다. |
| 30만 년 전, 1장 | [Spratt & Lisiecki의 해수면 자료](https://www.ncei.noaa.gov/access/paleo-search/study/19982)에서 300 ka의 짧은 시계열 추정값 −42.88m를 반올림하여 PaleoMIST의 현대 지형에 적용했습니다. |
| 8만~2,500년 전, 17장 | [Gowan, Evan J (2019), Global ice sheet reconstruction for the past 80000 years, PANGAEA](https://doi.org/10.1594/PANGAEA.905800). [PaleoMIST 1.0](https://www.nature.com/articles/s41467-021-21469-w)의 북미 최소 빙상 시나리오를 사용했습니다. 0.25도 격자를 0.5도 간격으로 읽고 접지빙이 25m를 넘는 영역을 따로 표시했습니다. |

현재 지형 한 장을 더하면 총 159장입니다. 지형 해설은 [미국 지질조사국의 판게아](https://www.usgs.gov/faqs/what-was-pangea)와 [히말라야](https://pubs.usgs.gov/gip/dynamic/himalaya.html), [미국 국립공원관리청의 캄브리아기](https://www.nps.gov/articles/000/cambrian-period.htm), [순다 대륙붕의 해수면 변화](https://ijog.geologi.esdm.go.id/index.php/IJOG/article/view/182) 등을 참고했습니다.

[변환 도구](Tools/paleogeography.py)를 다시 실행할 때는 다음 원본을 저장소의 `.build/earth-paleo`에 둡니다. 평소 빌드와 앱 실행에는 Python이 필요 없습니다.

| 저장할 파일 | 자료 |
| --- | --- |
| `cao.zip` | [1.8Ga_model_GSF.zip](https://zenodo.org/records/13628813/files/1.8Ga_model_GSF.zip?download=1) |
| `dem6.zip` | [PALEOMAP 6min × 6min NetCDF](https://zenodo.org/records/5460860/files/Scotese_Wright_2018_Maps_1-88_6minX6min_PaleoDEMS_nc.zip?download=1) |
| `plate.zip` | [paleomap_global_plate_model_v19o_r1c.zip](https://zenodo.org/records/7994000/files/paleomap_global_plate_model_v19o_r1c.zip?download=1) |
| `PaleoMIST.nc` | [Gowan 데이터 묶음](https://hs.pangaea.de/Maps/Global_Ice_Sheets/Gowan_ice_reconstruction.zip)의 `ice_reconstruction/global_grid/reconstruction_0.25_degree.nc` 파일 |

Python 3.12 가상 환경에서 저장소 루트를 기준으로 실행합니다.

```sh
python -m pip install numpy==2.6.0 scipy==1.18.1 netCDF4==1.7.6 pygplates==1.1.0 shapely==2.2.0
python Samples/EarthStory/Tools/paleogeography.py
python Samples/EarthStory/Tools/drift.py
```

도구는 [Paleogeography.bin](Resources/Paleogeography.bin)을 만들고 소스에 넣은 일곱 추정 좌표를 출력합니다. 파일은 `ESG2`로 시작합니다. 각 레코드에는 연대, 폭, 격자·압축·빙상 표시, 바이트 수, 고도 격자와 선택적 얼음 마스크가 있습니다. 고지형 복원 격자는 동일한 값이 이어지는 구간을 PackBits로 압축합니다. 복원도는 북극에서 시작하는 격자점, 상상도와 현재 지도는 셀 중심을 사용합니다. 동경 180도는 서경 180도로 연결합니다.

[drift.py](Tools/drift.py)는 완성된 지형 파일과 `cao.zip`, `plate.zip`을 읽어 [Drift.bin](Resources/Drift.bin)을 만듭니다. `ESF1` 뒤에 두 연대, 회전량 단위, 격자 폭과 2채널 8비트 배열이 순서대로 저장됩니다. 판 이동량은 180×90, 두 빙상 경계까지의 거리는 360×180 격자를 사용합니다.

## 사건별 참고 자료

### 지구의 시작

1. 약 45억 4천만 년 전 · **먼지가 지구가 되기까지** — [미국 지질조사국](https://www.usgs.gov/observatories/yvo/news/when-earths-history-did-yellowstones-volcanism-begin-lets-look-calendar-find) · [관련 자료 1](https://www.usgs.gov/media/images/a-200-kilogram-440-pound-fragment-canyon-diablo-meteorite-was-found-meteor-crater) · [관련 자료 2](https://science.nasa.gov/earth/facts/)
2. 약 45억 년 전 · **하늘에 짝이 생겼다** — [NASA](https://science.nasa.gov/moon/formation/) · [관련 자료 1](https://www.nasa.gov/centers-and-facilities/johnson/she-speaks-for-the-samples-meet-dr-juliane-gross-artemis-campaign-sample-curation-lead/)
3. 약 44억 년 전 · **모래알 속 타임캡슐** — [미국 지질조사국](https://www.usgs.gov/media/images/jack-hills-conglomerate-western-australia)
4. 약 34억 5천만 년 전 · **미생물이 쌓은 탑** — [NASA](https://science.nasa.gov/photojournal/pilbara-nw-australia/) · [관련 자료 1](https://home.nps.gov/articles/stromatolites-of-capitol-reef-national-park.htm)
5. 약 23억 3천만 년 전 · **공기가 달라지던 날들** — [NASA 우주생물학연구소](https://astrobiology.nasa.gov/nai/articles/2016/7/7/honing-in-on-the-great-oxygenation-event/index.html)
6. 약 6억 3,500만 년 전 · **눈덩이 지구가 녹다** — [Snowball Earth](https://www.snowballearth.org/capcarbs.html) · [관련 자료 1](https://www.snowballearth.org/pdf/Hoffman%28DuToit%29.pdf#page=5)

### 생명의 모험

7. 약 5억 5천만 년 전 · **납작한 바다의 주민들** — [남호주 국립공원청](https://www.parks.sa.gov.au/parks/nilpena-ediacara-national-park) · [관련 자료 1](https://www.samuseum.sa.gov.au/ediacara-biota-research) · [관련 자료 2](https://cdn.environment.sa.gov.au/environment/docs/Heritage-News-April-2024.pdf#page=1)
8. 약 5억 800만 년 전 · **눈이 다섯 개인 동물** — [로열 온타리오 박물관](https://burgess-shale.rom.on.ca/fossils/opabinia-regalis/) · [관련 자료 1](https://burgess-shale.rom.on.ca/science/the-burgess-shale/geological-background/how-old-is-the-burgess-shale/)
9. 약 3억 9천만 년 전 · **육지에 그늘이 드리우다** — [카디프 대학교](https://www.cardiff.ac.uk/news/view/2800919-earths-earliest-forest-revealed-in-somerset-fossils)
10. 약 2억 5,200만 년 전 · **바다가 숨을 잃다** — [MIT](https://news.mit.edu/2015/siberian-traps-end-permian-extinction-0916)
11. 약 1억 5천만 년 전 · **깃털과 이빨을 한 몸에** — [런던 자연사박물관](https://www.nhm.ac.uk/discover/what-were-the-first-birds-like.html)
12. 약 6,600만 년 전 · **한낮을 지운 충돌** — [텍사스 대학교](https://news.utexas.edu/2021/02/24/asteroid-dust-found-in-crater-closes-case-of-dinosaur-extinction/) · [관련 자료 1](https://science.nasa.gov/earth/earth-observatory/sediment-swirls-off-the-yucatan-149114/)

### 사람과 마을

13. 약 320만 년 전 · **두 발로 걸었던 루시** — [스미스소니언](https://humanorigins.si.edu/evidence/human-fossils/fossils/al-288-1) · [관련 자료 1](https://humanorigins.si.edu/evidence/human-fossils/species/australopithecus-afarensis)
14. 약 30만 년 전 · **낯익은 얼굴의 등장** — [막스 플랑크 연구소](https://www.eva.mpg.de/press/news/2017/2017-06-07-the-first-of-our-kind/)
15. 최소 5만 1,200년 전 · **벽에 남긴 한 장면** — [그리피스 대학교](https://news.griffith.edu.au/2024/07/04/cave-painting-in-indonesia-is-the-oldest-known-picture-story/)
16. 약 1만 4,400년 전 · **농사보다 먼저 구운 빵** — [유니버시티 칼리지 런던](https://www.ucl.ac.uk/news/2018/jul/bread-predates-agriculture-4000-years)
17. 기원전 7400년 무렵 · **지붕이 길이 된 마을** — [유네스코](https://whc.unesco.org/en/list/1405)
18. 약 9천 년 전 · **풀씨에서 옥수수까지** — [스미스소니언](https://www.smithsonianmag.com/smart-news/rethinking-corny-history-maize-180971038/)

### 도시와 교류

19. 기원전 3200년 무렵 · **진흙에 적어 둔 월급** — [메트로폴리탄 미술관](https://www.metmuseum.org/essays/uruk-the-first-city)
20. 약 5천 년 전 · **사막 한가운데 솟은 도시** — [유네스코](https://whc.unesco.org/en/list/1269)
21. 기원전 2570년 무렵 · **햇빛을 입은 피라미드** — [이집트 관광유물부](https://egymonuments.gov.eg/monuments/the-great-pyramid/)
22. 기원전 2500년 무렵 · **읽지 못한 도장 한 칸** — [메트로폴리탄 미술관](https://www.metmuseum.org/art/collection/search/324062)
23. 기원전 2세기 · **한 가닥보다 많은 길** — [유네스코](https://www.unesco.org/en/silk-roads/about-silk-roads) · [관련 자료 1](https://whc.unesco.org/en/list/1442)
24. 서기 79년 · **빵 굽던 도시의 마지막 날** — [폼페이 고고학공원](https://pompeiisites.org/wp-content/uploads/A-Guide-to-the-Pompeii-Excavations-2.pdf#page=126)

### 지식의 이동

25. 868년 · **천 년을 건너온 책 한 권** — [국제 둔황 프로젝트](https://idp.bl.uk/discover/learning/buddhism-on-the-silk-roads/articles/buddhism-on-the-ground/buddhist-texts-the-diamond-sutra/) · [관련 자료 1](https://idp.bl.uk/blog/the-diamond-sutra-on-display-text-panel-6-with-colophon/) · [관련 자료 2](https://idp.bl.uk/collection/51FDAEAFB4A24E2E9981692A98130BC8/)
26. 1324년 · **지도에 그려진 황금** — [메트로폴리탄 미술관](https://82nd-and-fifth.metmuseum.org/toah/ht/07/afu.html) · [관련 자료 1](https://education.nationalgeographic.org/resource/mali-empire/)
27. 1377년 · **활자를 모아 찍은 직지** — [유네스코](https://www.unesco.org/en/memory-world/baegun-hwasang-chorok-buljo-jikji-simche-yojeol-volii-second-volume-anthology-great-buddhist-priests)
28. 1446년 · **입 모양을 그린 글자** — [국립한글박물관](https://www.hangeul.go.kr/webzine/202010/sub1_3.html) · [관련 자료 1](https://www.unesco.org/en/memory-world/hunminjeongum-manuscript)
29. 1492년 이후 · **식탁을 바꾼 대서양** — [미국 의회도서관](https://blogs.loc.gov/loc/2018/08/george-washington-gardener-and-globalist/)
30. 1610년 1월 · **목성 곁에서 춤추는 점들** — [NASA](https://www.nasa.gov/general/415-years-ago-astronomer-galileo-discovers-jupiters-moons/)

### 과학과 혁명

31. 1665년 · **현미경 안의 작은 방** — [영국 왕립학회](https://pictures.royalsociety.org/image-rs-8428) · [관련 자료 1](https://prints.royalsociety.org/products/microscopic-view-of-cells-in-a-sliver-of-cork-rs-8428)
32. 1765년 · **열을 아끼는 두 번째 방** — [영국 과학박물관](https://collection.sciencemuseumgroup.org.uk/objects/co50928/watts-second-separate-condenser-1765-condensers)
33. 1804년 1월 1일 · **스스로 이름을 쓴 나라** — [미국 국무부 역사실](https://history.state.gov/milestones/1784-1800/haitian-rev) · [관련 자료 1](https://tile.loc.gov/storage-services/service/rbc/lcrbmrp/t8067/t8067.pdf#page=44) · [관련 자료 2](https://haitianinstitute.org/wp-content/uploads/2017/10/D%C3%A9claration-dinpendance-dHa%C3%AFti-_Texte-Fran%C3%A7ais.pdf#page=11)
34. 1835년 · **섬마다 다른 새의 얼굴** — [런던 자연사박물관](https://www.nhm.ac.uk/our-science/services/collections/zoology/birds/skins/hms-beagle.html) · [관련 자료 1](https://www.darwinproject.ac.uk/letters/darwins-life-letters/darwin-letters-1821-1836-childhood-beagle-voyage)
35. 1884년 · **지구에 기준선을 긋다** — [그리니치 왕립박물관](https://www.rmg.co.uk/royal-observatory/attractions/airy-transit-circle-telescope) · [관련 자료 1](https://www.rmg.co.uk/royal-observatory/attractions/stand-on-prime-meridian-line)
36. 1903년 12월 17일 · **모래밭 위의 12초** — [미국 국립공원관리청](https://www.nps.gov/articles/firstflight.htm)

### 세계의 변동

37. 1914년 12월 · **참호 사이의 짧은 휴전** — [HISTORY](https://www.history.com/articles/world-war-is-christmas-truce) · [관련 자료 1](https://shop.iwm.org.uk/blogs/news/wartime-christmas)
38. 1919년 3월 1일 · **거리로 번진 만세** — [국가기록원](https://theme.archives.go.kr/next/nationalArchives/subPage/nationalArchives11.do)
39. 1945년 8월 6일 · **멈춰 버린 손목시계** — [히로시마 평화기념자료관](https://hpmm-db.jp/list/detail/?cate=artifact&data_id=23425&search_type=detail)
40. 1947년 12월 · **손톱보다 작은 증폭기** — [컴퓨터 역사박물관](https://www.computerhistory.org/siliconengine/invention-of-the-point-contact-transistor/)
41. 1969년 7월 · **달 먼지에 찍은 발자국** — [NASA](https://nssdc.gsfc.nasa.gov/imgcat/html/object_page/a11_h_40_5878.html) · [관련 자료 1](https://www.nasa.gov/missions/apollo/apollo-11-mission-overview/)
42. 1989년 3월 · **문서를 잇는 거미줄** — [CERN](https://home.cern/science/computing/the-birth-of-the-web/short-history-web/)

### 함께 사는 별

43. 1990년 2월 14일 · **저 작은 점이 우리 집** — [NASA](https://science.nasa.gov/mission/voyager/voyager-1s-pale-blue-dot/)
44. 2015년 12월 12일 · **한 행성의 온도 약속** — [유엔기후변화협약](https://unfccc.int/process-and-meetings/the-paris-agreement) · [관련 자료 1](https://unfccc.int/files/essential_background/convention/application/pdf/english_paris_agreement.pdf)
45. 2022년 7월 11일 · **모래알만 한 우주** — [NASA](https://science.nasa.gov/mission/webb/webbs-first-images/) · [관련 자료 1](https://www.nasa.gov/news-release/president-biden-reveals-first-image-from-nasas-webb-telescope/)
46. 2022년 12월 26일 · **달 곁을 도는 다누리** — [한국항공우주연구원](https://www.kari.re.kr/KOR/contents/67)
47. 2026년 8월 12일 · **달 그림자의 대서양 횡단** — [NASA](https://science.nasa.gov/eclipses/future-eclipses/total-solar-eclipse-on-august-12-2026/) · [관련 자료 1](https://www.timeanddate.com/eclipse/in/iceland/reykjavik?iso=20260812)
48. 2026년 12월 29일 · **다시 만난 서울의 달** — [Time and Date](https://www.timeanddate.com/moon/phases/south-korea/seoul) · [미 해군천문대](https://aa.usno.navy.mil/calculated/moon/phases?year=2026) · [관련 자료 2](https://science.nasa.gov/moon/formation/)
