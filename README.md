# ONPOINT PWA (선수 + 코치 통합 웹앱)

중학교 팀 1개월 실전 테스트를 위한 **Vercel + Supabase** 배포용 정적 PWA입니다.
선수는 훈련·경기 일지를 쓰고, 코치는 실시간으로 일지를 확인해 피드백·처방 드릴·다음 미션을 보냅니다.
데이터는 Supabase REST/Realtime으로 즉시 동기화됩니다.

## 파일 구성

| 파일 | 역할 |
|---|---|
| `index.html` | 선수 + 코치 통합 단일 페이지 앱 (PWA 메타 태그·홈 화면 추가 안내 포함) |
| `config.js` | Supabase URL / anon key 설정. 비워 두면 이 기기 전용 미리보기 모드로 동작 |
| `manifest.json` | PWA 매니페스트 (`standalone`, 테마 색상 `#2563EB`) |
| `icon-192.png`, `icon-512.png` | ONPOINT 앱 아이콘 |
| `supabase-schema.sql` | 테이블 5개 + 인덱스 + RLS 정책 + Realtime 설정 (SQL Editor에 1회 실행) |
| `sw.js` | 서비스 워커 — 온라인일 땐 항상 최신, 오프라인일 땐 캐시된 화면으로 열기 |

## 배포 순서 (약 5분)

1. **Supabase 프로젝트 생성** → Dashboard의 **SQL Editor**에서 `supabase-schema.sql` 전체를 붙여넣고 **Run**.
   - `coaches`, `players`, `entries`, `feedback`, `report_checks` 테이블과 인덱스, RLS 정책, Realtime publication이 한 번에 생성됩니다.
2. **Project Settings → API**에서 `Project URL`과 `anon`(또는 publishable) key를 복사해 `config.js`에 입력.
   ```js
   window.ONPOINT_CONFIG = {
     supabaseUrl: "https://<your-project>.supabase.co",
     supabaseAnonKey: "<your-anon-key>"
   };
   ```
3. 이 폴더(`web-apps/onpoint-pwa`)를 Vercel에 정적 사이트로 배포합니다.
   ```bash
   cd web-apps/onpoint-pwa
   npx vercel --prod
   ```
   (Vercel 대시보드에서 Root Directory를 `web-apps/onpoint-pwa`로 지정해도 됩니다. 별도 빌드 명령은 필요 없습니다.)
4. 배포 주소를 선수·코치 휴대폰에서 엽니다.
   - **코치**: `코치로 시작하기` → 프로필 입력 → 자동 발급된 `ONP###` 초대 코드를 선수에게 공유
   - **선수**: `선수로 시작하기` → 프로필 입력 + 코치 초대 코드 입력 → 연결 완료
5. 홈 화면에 추가(PWA):
   - **iPhone Safari**: 하단 공유 버튼 → `홈 화면에 추가`
   - **Android Chrome**: 우측 상단 `⋮` → `앱 설치` / `홈 화면에 추가`

## 실시간 동작 흐름

- 선수가 일지를 저장하면 → 코치 `피드백 대기`에 실시간 도착
- 코치가 코멘트·추천 드릴(5종 중 하나 또는 직접 입력)·다음 미션을 저장하면 → 선수 `오늘 기록` 상단 미션 리마인드와 `피드백 노트`에 실시간 표시
- 선수가 `오늘 이 미션 완료 ✓`를 누르면 → `feedback.mission_done = true`로 저장되어 코치의 `피드백 완료` 카드에 즉시 `미션 완료 ✓` 표시
- 코치 `카톡 리포트` 탭: 주간 리포트 미리보기 → `리포트 복사하기`(클립보드 API + 실패 시 선택 박스 fallback) → `발송 완료 체크`가 `report_checks`에 저장

## 테스트 전 꼭 알아둘 점 (보안)

이 앱은 1개월 교내 테스트의 간편한 사용을 위해 **별도 로그인 없이**
기기에 저장한 `프로필 ID`와 Supabase anon key로 동작합니다.
`supabase-schema.sql`의 RLS 정책은 앱 기능에 필요한 CRUD만 열지만,
anon key를 아는 사람은 누구나 해당 Supabase 프로젝트의 팀 데이터에 접근할 수 있습니다.
**실제 서비스로 확장하기 전에는 Supabase Auth(익명/카카오/구글 로그인 등)와 `auth.uid()` 기반 소유자 RLS 정책으로 교체하세요.**

또한 프로필 재접속은 이 기기의 `localStorage`에 의존합니다. 설정의 `역할 다시 선택하기`는 서버 기록을 지우지 않지만, 로그인 기능이 없어 초기화 후에는 같은 프로필로 자동 재접속되지 않습니다(새 프로필 생성 필요). 테스트 중에는 초기화를 신중히 사용하세요.

## 미리보기 모드

`config.js`가 비어 있거나 예시 값(`YOUR_...`)이면 Supabase 연결 없이 **미리보기 모드**로 열립니다.
- 샘플 데이터(코치 박영서 `ONP123`, 선수 김민준·이서준)로 전체 화면을 바로 둘러볼 수 있습니다.
- 입력 내용은 이 기기 `localStorage`에만 저장됩니다.
- 선수 온보딩에서 `ONP123`을 입력해 새 선수를 연결해 볼 수도 있습니다.
