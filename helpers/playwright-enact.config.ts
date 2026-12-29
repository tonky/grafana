import fs from 'fs';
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
        return [path.resolve(rootDir, entry[0]), ...entry.slice(1)];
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
  const launchArgs = existingArgs.includes(blockGrafanaComArg) ? existingArgs : [...existingArgs, blockGrafanaComArg];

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

// Dependencies that only keep two projects from changing the same plugin at the same time.
// Playwright runs a dependency project whole, whatever specs it was given, so a shard with
// only the dependent spec would repeat tests assigned to other shards. Each shard has its own
// grafana-server, and these specs restore the plugin after each test and need nothing from the
// project they wait for. Set-up dependencies (`authenticate`, `createUserAndAuthenticate`,
// `dashboard-cujs-setup`) must never be listed here.
const orderingOnlyDependencies: Record<string, string> = {
  'grafana-e2etest-app-mt': 'grafana-e2etest-app',
  'plugin-catalog-mt': 'plugin-catalog',
};

// The specs of this invocation (helpers/playwright.sh), as absolute paths. Empty when it was
// given none, or anything but spec files: Playwright then runs the projects as upstream does.
function requestedSpecs(): string[] {
  const specs = (process.env.ENACT_PLAYWRIGHT_SPECS ?? '')
    .split('\n')
    .filter(Boolean)
    .map((spec) => path.resolve(rootDir, spec.replace(/(:\d+){1,2}$/, '')));
  return specs.every((spec) => fs.statSync(spec, { throwIfNoEntry: false })?.isFile()) ? specs : [];
}

// Without a requested spec in the dependency, drop the dependency. With one, keep the order and
// limit the dependency to the requested specs.
function limitOrderingDependencies(projects: typeof resolvedProjects): typeof resolvedProjects {
  const specs = requestedSpecs();
  if (!projects || specs.length === 0) {
    return projects;
  }
  const isIn = (spec: string, dir: string | undefined) => dir !== undefined && spec.startsWith(dir + path.sep);
  const limited = projects.map((project) => ({ ...project }));
  for (const [dependentName, dependencyName] of Object.entries(orderingOnlyDependencies)) {
    const dependent = limited.find((project) => project.name === dependentName);
    const dependency = limited.find((project) => project.name === dependencyName);
    if (!dependent?.dependencies?.includes(dependencyName) || !dependency) {
      continue;
    }
    // The dependent's directory lies inside the dependency's.
    const inDependency = specs.filter((spec) => isIn(spec, dependency.testDir) && !isIn(spec, dependent.testDir));
    if (inDependency.length > 0) {
      dependency.testMatch = inDependency;
    } else {
      dependent.dependencies = dependent.dependencies.filter((name) => name !== dependencyName);
    }
  }
  return limited;
}

export default {
  ...baseDefaultConfig,
  // Upstream traces every test (`retain-on-failure`) and throws the traces of passing ones
  // away. With two workers on four CPUs that pushes long tests past their 30 s limit, so
  // only a retry is traced; a failure still keeps its screenshot and error context.
  use: { ...baseDefaultConfig.use, trace: 'on-first-retry' as const },
  testDir: resolveFromRoot(baseDefaultConfig.testDir),
  reporter: resolvedReporters,
  projects: limitOrderingDependencies(resolvedProjects),
};
