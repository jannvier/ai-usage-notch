<img src="design/logo-glass.png" alt="Notch Island 아이콘" width="128">

# ai-usage-notch (Notch Island)

맥북 노치에 마우스를 올리면 **AI 사용량**이 펼쳐지는 작은 맥 앱이에요.
Claude · Codex · Antigravity의 5시간/주간 한도와 초기화 시간을 실시간으로 보여줘요.

*A tiny macOS notch app that shows your AI usage limits (Claude, Codex, Antigravity) — hover the notch, click to expand.*

## 이렇게 동작해요

| 단계 | 언제 | 보이는 것 |
|---|---|---|
| 닫힘 | 평소 | 노치와 똑같은 검은 영역 (티 안 남) |
| 미니멀 | 노치에 마우스를 올리면 | 서비스별 5시간 사용량 원 그래프 |
| 풀 | 클릭하면 | 요금제, 5시간·주간 사용량, 초기화 시간 + 배터리·YouTube Music·시계·앱 바로가기 위젯 |

- 배터리 잔량: 맥, 에어팟과 블루투스 헤드폰, 로지텍 Bolt 동글로 연결한 마우스와 키보드, 이 맥과 짝지어진 근처 아이폰과 아이패드를 고리로 보여줘요. 충전 중이면 초록색, 20% 이하면 빨간색이에요. 처음 한 번 블루투스 허용 창이 떠요.
- 노치 알림: 충전기나 에어팟을 연결할 때, AI 한도가 80%나 100%에 닿거나 초기화될 때, AI가 작업을 끝냈거나 허락을 기다릴 때 노치가 소리 없이 잠깐 커져요. AI 작업 알림은 각 도구에 훅을 등록해야 떠요 ([등록 방법](https://github.com/jannvier/ai-usage-notch/releases/tag/v0.5.0)).
- 리퀴드 글래스 디자인 (켜고 끌 수 있어요)
- 위젯 켜기/끄기, 순서 바꾸기
- 앱 바로가기: 자주 쓰는 앱을 노치에 추가
- YouTube Music: Chrome(또는 YouTube Music 앱)에서 재생 중인 곡, 앨범 사진, 이전·재생·다음 버튼, 재생 바를 누르거나 끌어서 위치 이동

## 지원하는 AI 서비스

| 서비스 | 보이는 정보 | 어디서 가져오나 | 허용 창 |
|---|---|---|---|
| Claude | 요금제, 5시간·주간 한도 | Claude Code 로그인 정보 | 키체인 1번 ("항상 허용") |
| Codex | 요금제, 5시간·주간 한도 | Codex 사용 기록 (`~/.codex/sessions`) | 없음 |
| Antigravity | 요금제, 5시간·주간 한도 | 실행 중인 Antigravity 앱 | 없음 |
| Obsidian (기본 꺼짐) | 노트 연결 그래프 | 지금 쓰는 보관함의 `.md` 파일 속 `[[링크]]` | 보관함이 데스크탑·문서 폴더에 있으면 1번 |
| DeepSeek · OpenRouter · Kimi · SiliconFlow | API 잔액 | 직접 넣은 API 키 | 업데이트 뒤 키체인 1번 |
| 직접 추가 | 아무 숫자 | 사용량 API 주소 + JSON 경로 | 없음 |

> Obsidian 카드는 사용량을 보여주는 카드가 아니에요. 노트 연결 그림이 보이고, 누르면 Obsidian이 열리는 바로가기예요. 그 밖의 기능은 없어요.
> 보관함에 "은하 그래프" 플러그인(`jannvier-eunha-graph`)이 켜져 있으면, 연결 그림 대신 그 플러그인의 은하가 같은 설정으로 떠요. 플러그인 파일은 읽기만 하고, 카드 안에서는 인터넷 연결을 막아 둬요.

> Claude와 Antigravity 사용량은 공개 API가 아니라 각 도구가 내부적으로 쓰는 통로로 가져와요. 업데이트로 갑자기 안 될 수 있어요.

## 설치

**필요한 것:** macOS 26 이상, 애플 실리콘(M1 이상) 맥북 (노치 없는 화면에서는 검은 알약 모양으로 보여요)

1. [Releases](https://github.com/jannvier/ai-usage-notch/releases/latest)에서 `NotchIsland.zip`을 받아 압축을 풀어요.
2. `NotchIsland.app`을 응용 프로그램 폴더로 옮겨요.
3. 처음 열 때 "확인되지 않은 개발자" 창이 떠요 (애플 공증을 안 받은 앱이라서). 둘 중 하나를 해주세요.
   - **시스템 설정 → 개인정보 보호 및 보안 → 아래쪽 "그래도 열기"**
   - 또는 터미널에서:
     ```bash
     xattr -dr com.apple.quarantine /Applications/NotchIsland.app
     ```

### 직접 빌드 (Xcode 명령줄 도구 필요)

```bash
git clone https://github.com/jannvier/ai-usage-notch.git
cd ai-usage-notch
./build.sh          # 빌드 → /Applications 설치 → 실행
./build.sh release  # 배포용 build/NotchIsland.zip 만들기
```

직접 빌드하면 "확인되지 않은 개발자" 창이 뜨지 않아요.

## 처음 쓸 때

- 노치에 마우스를 올리고 클릭 → **⚙ 위젯 편집 → AI 서비스 관리**에서 볼 서비스를 고르고 API 키를 넣어요.
- Claude는 카드의 **연결하기**를 누르면 키체인 허용 창이 한 번 떠요. "항상 허용"을 눌러주세요.
- YouTube Music 위젯을 쓰려면 (Chrome에서 music.youtube.com 재생 중일 때):
  1. 처음에 "NotchIsland가 Google Chrome을 제어하려고 합니다" 창이 뜨면 **허용**
  2. Chrome 메뉴 **보기 → 개발자 → Apple Events의 JavaScript 허용**을 켜기
     (이 설정은 Chrome 제어가 허용된 다른 앱도 Chrome 페이지를 읽을 수 있게 해요. 싫으면 안 켜도 되고, 그럼 곡 정보·버튼만 안 나와요)
- 로그인할 때 자동으로 켜지게 하려면 설정에서 "로그인 시 자동 실행"을 켜요 (기본은 꺼짐).

## 개인정보

- 모든 데이터는 **내 맥 안에서만** 읽어요. 이 앱은 따로 서버로 아무것도 보내지 않아요.
  - Claude 사용량: Claude Code 로그인 정보로 `api.anthropic.com`에 직접 물어봐요.
  - Antigravity 사용량: 내 맥에서 실행 중인 Antigravity(`127.0.0.1`)에 물어봐요.
  - Obsidian: 카드를 켰을 때만 보관함의 노트를 읽어요. 내용은 보내거나 저장하지 않고, 그림을 유지하려고 그래프에 나온 노트의 경로와 점 위치만 `~/Library/Application Support/NotchIsland/obsidian-graph.json`에 저장해요.
  - API 키 서비스: 넣은 키로 해당 서비스 주소에 직접 물어봐요.
  - YouTube Music: 내 맥의 Chrome에 열린 탭에서만 읽어요. 곡 제목은 로그에도 남기지 않아요.
- API 키와 직접 추가한 서비스는 맥 **키체인**에 암호화해서 저장돼요. v0.5.8까지 쓰던 `secrets.json` 파일은 자동으로 키체인으로 옮긴 뒤 지워요.
  - 정식 서명이 없는 앱이라, 업데이트한 뒤에는 맥이 키체인 허용을 다시 물을 수 있어요.
- Claude Code 토큰이 만료되면, 앱이 Claude Code CLI에 아주 짧은 질문(Haiku, "ok")을 보내서 토큰을 갱신해요. 사용량이 아주 조금 들어요.
- 로그: `~/Library/Logs/NotchIsland.log` (토큰·키는 기록하지 않아요)

## 알려진 한계

- Codex 숫자는 **Codex를 쓸 때만** 바뀌어요. ChatGPT 채팅(chatgpt.com·앱) 한도는 따로 세어지고 조회할 방법이 없어서 안 보여요.
- Antigravity는 앱이 켜져 있을 때만 새로 받아와요. 꺼져 있으면 마지막 값을 보여줘요. Gemini 앱(gemini.google.com) 채팅 한도는 따로 세어지고 조회할 방법이 없어서 안 보여요.
- YouTube Music은 Chrome에서만 돼요 (Safari·다른 브라우저는 아직 안 됨).
- Perplexity, Higgsfield처럼 공식 사용량 조회 통로가 없는 서비스는 기본 지원하지 않아요.

## 상표

Claude, ChatGPT, Gemini 등은 각 회사의 상표이고, 이 프로젝트는 그 회사들과 관계없는 개인 오픈소스예요.
서비스 로고는 이 저장소에 포함돼 있지 않고, 사용자의 맥에 설치된 앱에서 실행할 때 불러와요.

## 라이선스

[MIT](LICENSE)
