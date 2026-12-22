import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

/**
 * The install contract from the README Quick Start: one installer, no hand step.
 * It lives in the backend suite because that is the vitest surface CI runs
 * (`npm run test:coverage`). It reads repository files only; nothing in src/.
 */
const repoRoot = resolve(__dirname, '../../..');
const installer = resolve(repoRoot, 'setup.sh');
const oneLiner = 'bash <(curl -fsSL https://raw.githubusercontent.com/simongonzalezdc/GameStory-Lab/main/setup.sh)';

const read = (rel: string): string => readFileSync(resolve(repoRoot, rel), 'utf8');

const section = (text: string, from: string, to: string): string => {
  const start = text.indexOf(from);
  const end = text.indexOf(to, start);
  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);
  return text.slice(start, end);
};

// The hand steps the installer replaced (check 7, class A).
const copyEnv = /cp \.env\.example/;
const composeUp = /docker-compose up/;
const pipedInstaller = /curl[^\n]*\|\s*sh/;

describe('installer documentation contract', () => {
  it('setup.sh parses and prints its usage', () => {
    const syntax = spawnSync('bash', ['-n', installer], { encoding: 'utf8' });
    expect(syntax.status).toBe(0);

    const help = spawnSync('bash', [installer, '--help'], { encoding: 'utf8' });
    expect(help.status).toBe(0);
    expect(help.stdout).toContain('--reconfigure');
    expect(help.stdout).toContain('Enter = local Ollama, no key');
    expect(help.stdout).toContain('Ollama is not installed. Install it locally now? [Y/n]');
  });

  it('the README quick start is the one-liner and the README carries no hand step', () => {
    const readme = read('README.md');
    const quickStart = section(readme, '## 🚀 Quick Start', '## 🏗️ Architecture');
    expect(quickStart).toContain(oneLiner);
    expect(quickStart).toContain('./setup.sh --reconfigure');
    expect(readme).not.toMatch(copyEnv);
    expect(readme).not.toMatch(composeUp);
    expect(readme).not.toMatch(pipedInstaller);
  });

  it('SETUP.md keeps the hand steps below a contributors heading only', () => {
    const setup = read('SETUP.md');
    const userPath = setup.slice(0, setup.indexOf('## For contributors'));
    expect(userPath.length).toBeGreaterThan(0);
    expect(userPath).toContain(oneLiner);
    expect(userPath).not.toMatch(copyEnv);
    expect(userPath).not.toMatch(composeUp);
    expect(setup).not.toMatch(/Add your API keys to `\.env`/);
  });

  it('the installer applies migrations without a prompt (db:deploy)', () => {
    const scripts = JSON.parse(read('package.json')).scripts as Record<string, string>;
    expect(scripts['db:deploy']).toContain('prisma migrate deploy');
    const installerSource = readFileSync(installer, 'utf8');
    expect(installerSource).toContain('npm run db:deploy');
    expect(installerSource).not.toMatch(/npm run db:migrate\n/);
  });

  it('the frontend finds the backend the installer configured', () => {
    // The installer writes VITE_API_URL from .env PORT; the source must still read that variable.
    const api = read('packages/frontend/src/services/api.ts');
    expect(api).toContain('import.meta.env.VITE_API_URL');
    expect(readFileSync(installer, 'utf8')).toContain('printf \'VITE_API_URL=http://localhost:%s\\n\' "$BACKEND_PORT"');
  });
});
