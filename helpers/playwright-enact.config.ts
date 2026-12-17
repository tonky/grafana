import path from 'path';

import baseDefaultConfig from '../playwright.config';

const rootDir = path.resolve(__dirname, '..');

function resolveFromRoot(p: string | undefined): string | undefined {
  if (!p || path.isAbsolute(p)) {
    return p;
  }
  return path.resolve(rootDir, p);
}

// Block live `grafana.com` fetches ONLY for the `smoke` project (where
// `accessibility.spec.ts` audits NewsPanel `editPanel=12` with Axe and external
// blog posts with empty `<a>` tags break `link-name`). Other projects such as
// `grafana-e2etest-panel` (`panelLoading.spec.ts`) assert zero panel error
// banners and require NewsPanel's RSS load to succeed.
const blockGrafanaComArg = '--host-resolver-rules=MAP grafana.com ~NOTFOUND';

const resolvedReporters = Array.isArray(baseDefaultConfig.reporter)
  ? baseDefaultConfig.reporter.map((entry) => {
      if (Array.isArray(entry) && typeof entry[0] === 'string' && entry[0].startsWith('.')) {
        return [path.resolve(rootDir, entry[0]), ...entry.slice(1)] as typeof entry;
      }
      return entry;
    })
  : baseDefaultConfig.reporter;

const resolvedProjects = baseDefaultConfig.projects?.map((project) => {
  const baseUse =
    project.use?.storageState && typeof project.use.storageState === 'string'
      ? { ...project.use, storageState: resolveFromRoot(project.use.storageState) }
      : project.use;

  if (project.name !== 'smoke') {
    return {
      ...project,
      testDir: resolveFromRoot(project.testDir),
      use: baseUse,
    };
  }

  const existingArgs = baseUse?.launchOptions?.args ?? baseDefaultConfig.use?.launchOptions?.args ?? [];
  const launchArgs = existingArgs.includes(blockGrafanaComArg)
    ? existingArgs
    : [...existingArgs, blockGrafanaComArg];

  return {
    ...project,
    testDir: resolveFromRoot(project.testDir),
    use: {
      ...baseUse,
      launchOptions: {
        ...baseDefaultConfig.use?.launchOptions,
        ...baseUse?.launchOptions,
        args: launchArgs,
      },
    },
  };
});

export default {
  ...baseDefaultConfig,
  // Upstream traces every test (`retain-on-failure`) and throws the traces of passing ones
  // away. With two workers on four CPUs that pushes long tests past their 30 s limit, so
  // only a retry is traced; a failure still keeps its screenshot and error context.
  use: { ...baseDefaultConfig.use, trace: 'on-first-retry' as const },
  testDir: resolveFromRoot(baseDefaultConfig.testDir),
  reporter: resolvedReporters,
  projects: resolvedProjects,
};
