import path from 'path';

import baseDefaultConfig from '../playwright.config';

const rootDir = path.resolve(__dirname, '..');

function resolveFromRoot(p: string | undefined): string | undefined {
  if (!p || path.isAbsolute(p)) {
    return p;
  }
  return path.resolve(rootDir, p);
}

const existingArgs = baseDefaultConfig.use?.launchOptions?.args ?? [];
// Prevent live external `grafana.com` fetches (e.g. NewsPanel fetching live
// `https://grafana.com/blog/news.xml` during `accessibility.spec.ts`, where an
// upstream blog post with an empty `<a>` breaks Axe `link-name` checks).
// `page.route(...)` mocks (like `canvas-icon-mappings.spec.ts`) still intercept
// before DNS resolution.
const blockGrafanaComArg = '--host-resolver-rules=MAP grafana.com ~NOTFOUND';
const launchArgs = existingArgs.includes(blockGrafanaComArg)
  ? existingArgs
  : [...existingArgs, blockGrafanaComArg];

const resolvedReporters = Array.isArray(baseDefaultConfig.reporter)
  ? baseDefaultConfig.reporter.map((entry) => {
      if (Array.isArray(entry) && typeof entry[0] === 'string' && entry[0].startsWith('.')) {
        return [path.resolve(rootDir, entry[0]), ...entry.slice(1)] as typeof entry;
      }
      return entry;
    })
  : baseDefaultConfig.reporter;

const resolvedProjects = baseDefaultConfig.projects?.map((project) => ({
  ...project,
  testDir: resolveFromRoot(project.testDir),
  use: project.use?.storageState && typeof project.use.storageState === 'string'
    ? { ...project.use, storageState: resolveFromRoot(project.use.storageState) }
    : project.use,
}));

export default {
  ...baseDefaultConfig,
  testDir: resolveFromRoot(baseDefaultConfig.testDir),
  reporter: resolvedReporters,
  projects: resolvedProjects,
  use: {
    ...baseDefaultConfig.use,
    launchOptions: {
      ...baseDefaultConfig.use?.launchOptions,
      args: launchArgs,
    },
  },
};
