#!/usr/bin/env node
// Global Antigravity adapter. Retains Antigravity's real transcript path,
// injects context via the non-deprecated systemMessage step, and resolves
// newly opened PRs on PostToolUse (where Antigravity omits tool stdout).
const { execFileSync } = require('child_process');
const path = require('path');

const GH_PR_CREATE_RE =
  /(?:^|[;&|\n(])\s*(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|"[^"]*"|\S*)\s+)*(?:\S*\/)?gh\s+(?:(?:-R|--repo)(?:\s+|=)\S+\s+)?pr\s+create(?:\s|$)/;
const SLUG_RE = /^[A-Za-z0-9_.-]+$/;

function normalizeHead(rawHead) {
  if (typeof rawHead !== 'string') return '';
  const trimmed = rawHead.trim();
  if (!trimmed) return '';
  const idx = trimmed.lastIndexOf(':');
  return idx >= 0 ? trimmed.slice(idx + 1).trim() : trimmed;
}

function extractAntigravityPrCreate(input) {
  if (input.error && String(input.error).trim()) return null;
  const tc = input.toolCall;
  if (!tc || typeof tc !== 'object') return null;
  const name = typeof tc.name === 'string' ? tc.name : '';
  const args = tc.args && typeof tc.args === 'object' ? tc.args : {};

  if (name === 'run_command') {
    const cmd =
      typeof args.CommandLine === 'string'
        ? args.CommandLine
        : typeof args.command === 'string'
          ? args.command
          : '';
    if (!cmd || !GH_PR_CREATE_RE.test(cmd) || /(?:^|\s)--help(?:\s|$)/.test(cmd)) {
      return null;
    }
    const repoMatch = cmd.match(
      /(?:^|\s)(?:-R|--repo)(?:\s+|=)([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)(?:\s|$)/,
    );
    const headMatch = cmd.match(
      /(?:^|\s)(?:-H|--head)(?:\s+|=)(?:'([^']+)'|"([^"]+)"|([^\s'"]+))/,
    );
    const rawHead = headMatch ? headMatch[1] || headMatch[2] || headMatch[3] || '' : '';
    return {
      toolName: name,
      toolInput: args,
      head: normalizeHead(rawHead),
      repo: repoMatch ? repoMatch[1] : '',
      fallbackTitle: '',
    };
  }

  if (name === 'call_mcp_tool') {
    const serverName =
      typeof args.ServerName === 'string'
        ? args.ServerName
        : typeof args.serverName === 'string'
          ? args.serverName
          : '';
    const mcpTool =
      typeof args.ToolName === 'string'
        ? args.ToolName
        : typeof args.toolName === 'string'
          ? args.toolName
          : '';
    if (mcpTool !== 'create_pull_request' || !serverName.toLowerCase().includes('github')) {
      return null;
    }
    const mcpArgs =
      args.Arguments && typeof args.Arguments === 'object'
        ? args.Arguments
        : args.arguments && typeof args.arguments === 'object'
          ? args.arguments
          : {};
    const owner = typeof mcpArgs.owner === 'string' ? mcpArgs.owner.trim() : '';
    const repo = typeof mcpArgs.repo === 'string' ? mcpArgs.repo.trim() : '';
    return {
      toolName: name,
      toolInput: args,
      head: normalizeHead(mcpArgs.head),
      repo: SLUG_RE.test(owner) && SLUG_RE.test(repo) ? `${owner}/${repo}` : '',
      fallbackTitle: typeof mcpArgs.title === 'string' ? mcpArgs.title.trim() : '',
    };
  }

  if (/^mcp_.*create_pull_request$/i.test(name)) {
    const owner = typeof args.owner === 'string' ? args.owner.trim() : '';
    const repo = typeof args.repo === 'string' ? args.repo.trim() : '';
    return {
      toolName: name,
      toolInput: args,
      head: normalizeHead(args.head),
      repo: SLUG_RE.test(owner) && SLUG_RE.test(repo) ? `${owner}/${repo}` : '',
      fallbackTitle: typeof args.title === 'string' ? args.title.trim() : '',
    };
  }

  return null;
}

function resolveOpenPr(prInfo, cwd) {
  let head = prInfo.head;
  if (!head) {
    try {
      head = execFileSync('git', ['rev-parse', '--abbrev-ref', 'HEAD'], {
        cwd,
        encoding: 'utf8',
        timeout: 2000,
        stdio: ['ignore', 'pipe', 'ignore'],
      }).trim();
    } catch {
      return null;
    }
  }
  if (!head || head === 'HEAD') return null;

  const ghArgs = [
    'pr',
    'list',
    '--head',
    head,
    '--state',
    'open',
    '--limit',
    '1',
    '--json',
    'number,title,url',
  ];
  if (prInfo.repo) {
    ghArgs.push('--repo', prInfo.repo);
  }

  try {
    const raw = execFileSync('gh', ghArgs, {
      cwd,
      encoding: 'utf8',
      timeout: 3000,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    const list = JSON.parse(raw || '[]');
    const pr = Array.isArray(list) ? list[0] : null;
    if (!pr || !pr.number) return null;
    return {
      number: pr.number,
      title: String(pr.title || prInfo.fallbackTitle || ''),
      html_url: String(pr.url || pr.html_url || ''),
    };
  } catch {
    return null;
  }
}

const phase = process.argv[2] || 'before-agent';
let raw = '';
process.stdin.on('data', chunk => {
  raw += chunk;
});
process.stdin.on('end', () => {
  let input = {};
  try {
    input = JSON.parse(raw || '{}');
  } catch {}
  const cwd = input.cwd || input.workspacePaths?.[0] || process.cwd();
  const here = __dirname;

  if (phase === 'post-tool') {
    const prInfo = extractAntigravityPrCreate(input);
    if (prInfo) {
      const resolved = resolveOpenPr(prInfo, cwd);
      if (resolved) {
        const announcePayload = JSON.stringify({
          session_id: input.conversationId || '',
          transcript_path: input.transcriptPath || '',
          cwd,
          hook_event_name: 'PostToolUse',
          tool_name: prInfo.toolName,
          tool_input: prInfo.toolInput,
          tool_response: resolved,
        });
        try {
          execFileSync('bash', [path.join(here, 'huddle-pr-announce.sh')], {
            cwd,
            input: announcePayload,
            stdio: ['pipe', 'ignore', 'ignore'],
            timeout: 4500,
          });
        } catch {}
      }
    }
    process.stdout.write('{}');
    return;
  }

  const start = phase === 'before-agent' && input.invocationNum === 0;
  const hookEvent = start ? 'SessionStart' : 'UserPromptSubmit';
  const payload = JSON.stringify({
    session_id: input.conversationId || '',
    transcript_path: input.transcriptPath || '',
    cwd,
    hook_event_name: hookEvent,
    source: 'startup',
  });
  const run = (script, timeout = 9000) => {
    try {
      return execFileSync('bash', [path.join(here, script)], {
        cwd,
        input: payload,
        encoding: 'utf8',
        timeout,
      });
    } catch {
      return '';
    }
  };
  const output = start
    ? run('huddle-session-start.sh', 15000)
    : run('huddle-poll.sh', 9000);
  const trimmed = output.trim();
  process.stdout.write(
    JSON.stringify({
      injectSteps: trimmed ? [{ systemMessage: { systemMessage: trimmed } }] : [],
    }),
  );
});
