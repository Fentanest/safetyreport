// docs/releases/v<VERSION>.md(사람이 쓰는 릴리즈 노트, 예: docs/releases/v2.1.3.md)에서
// Google Play 내부 테스트 업로드용 "출시 노트"(whatsnew-ko-KR)를 만든다.
//
// 변환 규칙:
// - 제목 줄(파일 맨 위 **나만의 안전신문고 Android 앱 v... · 빌드 ...**)과
//   **Full Changelog**: ... 줄은 제거한다(사용자에게 보여줄 내용이 아님).
// - 마크다운 기호(#, *, `)는 제거하고 글자만 남긴다.
// - 목록(- ...)은 "• "로 바꾼다.
// - Google Play "whats new" 글자 수 제한(500자)을 넘으면 문장 단위로 잘라서
//   500자 이내로 맞추고, "…" 같은 말줄임표를 붙이지 않는다.
//
// 환경변수(둘 다 기본 off, 기존 호출자는 영향 없음):
// - WHATSNEW_ALLOW_MISSING=1: 해당 버전 노트 파일이 없어도 실패하지 않고 짧은 기본 문구로 대체한다
//   (build-apk.yml push 경로, 2026-10-13 사용자 결정). 노트 파일이 있으면 항상 노트 기반 생성이 우선한다.
// - ANDROID_VERSION_CODE: 위 대체 문구에 괄호로 넣을 versionCode. 없으면 VERSION 파일의 `+N`을 쓴다.
// - WHATSNEW_TEXT: 수동 alpha 업로드에서 사람이 입력한 출시 노트. 있으면 노트 파일보다 우선한다(500자 초과면 실패).
// - WHATSNEW_UNRELEASED=1: 버전별 노트(v<이름>.md) 대신 docs/releases/unreleased.md(다음 버전 번호가 정해지기 전
//   누적하는 미출시 노트)를 쓴다. 비어 있거나(주석만) 없으면 기본 문구. Play alpha 수동 업로드가 쓴다.
// - WHATSNEW_COMMIT: 대체 문구 끝에 붙일 짧은 커밋 해시.
//
// 이 파일은 CLI로도, 라이브러리로도 쓴다(단위 시험은 scripts/generate_whatsnew.test.mjs).

export const PLAY_WHATS_NEW_LIMIT = 500;

/** "**bold**", "`code`" 등 마크다운 강조 기호만 제거하고 글자는 남긴다. */
function stripInlineMarkdown(text) {
  return text.replace(/\*\*/g, '').replace(/`/g, '').trim();
}

/**
 * 릴리즈 노트 마크다운을 "항목" 배열로 분해한다.
 * 각 항목은 { isHeader: boolean, sentences: string[] } 형태다.
 * - 제목 줄(파일의 첫 비어있지 않은 줄)과 **Full Changelog** 줄은 버린다.
 * - "### 제목" 줄은 헤더 항목(문장 1개, 쪼개지 않음)으로 만든다.
 * - "- 내용" 줄은 목록 항목으로 만들고, 내용을 문장 단위로 쪼갠다.
 */
function parseReleaseNotes(markdown) {
  const lines = markdown.replace(/\r\n/g, '\n').split('\n');
  const entries = [];
  let titleSkipped = false;

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (line === '') continue;

    if (!titleSkipped) {
      // 파일의 첫 비어있지 않은 줄은 항상 "**... v<버전> · 빌드 ...**" 제목이다.
      titleSkipped = true;
      continue;
    }

    if (/^\*\*Full Changelog\*\*/i.test(line)) {
      // Full Changelog 링크 줄 이후에는 사용자에게 보여줄 내용이 없다.
      break;
    }

    if (/^#+\s*/.test(line)) {
      const headerText = stripInlineMarkdown(line.replace(/^#+\s*/, ''));
      if (headerText) entries.push({ isHeader: true, sentences: [headerText] });
      continue;
    }

    if (/^-\s*/.test(line)) {
      const bulletText = stripInlineMarkdown(line.replace(/^-\s*/, ''));
      if (!bulletText) continue;
      const sentences = splitSentences(bulletText);
      entries.push({ isHeader: false, sentences });
      continue;
    }

    // 예상 밖 줄(리스트도 헤더도 아님)은 그대로 한 문장짜리 목록 항목으로 다룬다.
    const text = stripInlineMarkdown(line);
    if (text) entries.push({ isHeader: false, sentences: splitSentences(text) });
  }

  return entries;
}

/** 끝맺음 기호와 그 뒤의 닫는 따옴표·괄호를 포함해 문장을 나눈다. */
function splitSentences(text) {
  // 말줄임표의 마지막 점은 문장 끝에서 제외하고, 경계의 공백만 나눈다.
  return text.trim().split(/(?<=(?:[!?]|(?<!\.)\.)[\p{Pe}\p{Pf}"']*)\s+/u);
}

/**
 * entries를 Google Play 글자 수 제한(기본 500자) 안에서 문장 단위로 조립한다.
 * 제한을 넘기면 그 자리에서 멈추고(이후 항목은 버림), "…" 등 말줄임표를 붙이지 않는다.
 */
export function assembleWhatsNew(entries, limit = PLAY_WHATS_NEW_LIMIT) {
  const resultLines = [];

  const fits = candidateLines => candidateLines.join('\n').length <= limit;

  outer:
  for (const entry of entries) {
    if (entry.isHeader) {
      const candidate = [...resultLines, entry.sentences[0]];
      if (!fits(candidate)) break outer;
      resultLines.push(entry.sentences[0]);
      continue;
    }

    let buffer = '';
    for (const sentence of entry.sentences) {
      const candidateBuffer = buffer ? `${buffer} ${sentence}` : sentence;
      const candidateLines = [...resultLines, `• ${candidateBuffer}`];
      if (!fits(candidateLines)) {
        if (buffer) resultLines.push(`• ${buffer}`);
        break outer;
      }
      buffer = candidateBuffer;
    }
    resultLines.push(`• ${buffer}`);
  }

  return resultLines.join('\n').trimEnd();
}

/** docs/releases/v<VERSION>.md 전체 마크다운 텍스트를 받아 whatsnew-ko-KR 본문을 돌려준다. */
export function generateWhatsNew(markdown, limit = PLAY_WHATS_NEW_LIMIT) {
  const entries = parseReleaseNotes(markdown);
  return assembleWhatsNew(entries, limit);
}

// WHATSNEW_ALLOW_MISSING=1 이면 노트 파일이 없어도 실패하지 않고 짧은 기본 문구로 대체한다
// (2026-10-13 사용자 결정 — push(main) 빌드에서 매 번 새 versionCode 로 Play alpha 트랙에 올릴 때 씀).
// 설정하지 않으면(기존 호출자: 정식 릴리스 경로, play-track.yml) 노트 파일이 없으면 그대로 실패한다.
export function buildFallbackWhatsNew(buildName, versionCode, commit = '') {
  const base = versionCode ? `테스트 빌드 ${buildName} (${versionCode})` : `테스트 빌드 ${buildName}`;
  return commit ? `${base} · ${commit}` : base;
}

async function main() {
  const { readFile, writeFile, mkdir } = await import('node:fs/promises');
  const { resolve } = await import('node:path');

  const rawVersion = (await readFile(resolve('VERSION'), 'utf8')).trim();
  const buildName = rawVersion.split('+')[0];
  const releaseNotePath = resolve('docs', 'releases', `v${buildName}.md`);
  const allowMissing = process.env.WHATSNEW_ALLOW_MISSING === '1';

  let whatsNew;
  const manual = (process.env.WHATSNEW_TEXT || '').trim();
  const unreleased = process.env.WHATSNEW_UNRELEASED === '1';
  const notePath = unreleased ? resolve('docs', 'releases', 'unreleased.md') : releaseNotePath;
  const commit = (process.env.WHATSNEW_COMMIT || '').trim();
  if (manual) {
    if ([...manual].length > PLAY_WHATS_NEW_LIMIT) {
      console.error(`::error::입력한 출시 노트가 ${PLAY_WHATS_NEW_LIMIT}자를 넘습니다(${[...manual].length}자).`);
      process.exit(1);
    }
    whatsNew = manual;
  } else try {
    let markdown = (await readFile(notePath, 'utf8')).replace(/<!--[\s\S]*?-->/g, '');
    // 변환기는 첫 줄을 버전 제목으로 보고 버린다. unreleased.md 에는 제목이 없으므로 자리표시 제목을 붙인다.
    if (unreleased) markdown = `미출시 변경\n${markdown}`;
    whatsNew = generateWhatsNew(markdown);
    if (!whatsNew && unreleased) throw Object.assign(new Error('empty'), { code: 'ENOENT' });
    if (!whatsNew) {
      console.error(`::error::docs/releases/v${buildName}.md 에서 추출한 출시 노트가 비어 있습니다.`);
      process.exit(1);
    }
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
    if (!allowMissing) {
      console.error(`::error::출시 노트가 없습니다: docs/releases/v${buildName}.md (버전 노트 없이 Play 에 올리지 않습니다)`);
      process.exit(1);
    }
    const versionCode = (process.env.ANDROID_VERSION_CODE || rawVersion.split('+')[1] || '').trim();
    whatsNew = buildFallbackWhatsNew(buildName, versionCode, commit);
    console.log(`⚠️ 출시 노트가 없거나 비어 있어 기본 문구로 대체합니다: ${unreleased ? 'docs/releases/unreleased.md' : `docs/releases/v${buildName}.md`}`);
  }

  const outDir = resolve('whatsnew');
  await mkdir(outDir, { recursive: true });
  const outPath = resolve(outDir, 'whatsnew-ko-KR');
  await writeFile(outPath, whatsNew, 'utf8');
  console.log(`✅ ${outPath} (${whatsNew.length}자)`);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main();
}
