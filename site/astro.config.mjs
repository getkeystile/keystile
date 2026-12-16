// @ts-check
import { defineConfig, passthroughImageService } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightLlmsTxt from 'starlight-llms-txt';

const repo = 'https://github.com/getkeystile/keystile';
const raw = 'https://raw.githubusercontent.com/getkeystile/keystile/main';

export default defineConfig({
  site: 'https://getkeystile.github.io',
  base: '/keystile',
  // Images are served as they are: sharp is not called (docs/dependencies.md).
  image: { service: passthroughImageService() },
  // The screenshots are in ../docs/images, which README.md uses too.
  vite: { server: { fs: { allow: ['..'] } } },
  integrations: [
    starlight({
      title: 'keystile',
      description: 'A credential-brokering proxy for AI agents.',
      logo: {
        light: './src/assets/logo-light.svg',
        dark: './src/assets/logo-dark.svg',
        replacesTitle: true,
      },
      favicon: '/favicon.svg',
      social: [{ icon: 'github', label: 'GitHub', href: repo }],
      editLink: { baseUrl: `${repo}/edit/main/site/` },
      customCss: ['./src/styles/custom.css'],
      // No window frame without a title: no dots over a shell block.
      expressiveCode: { defaultProps: { frame: 'code' } },
      components: { Hero: './src/components/Hero.astro' },
      plugins: [
        starlightLlmsTxt({
          description:
            "keystile is a credential-brokering proxy for AI agents, written in OCaml. The agent sends its HTTPS traffic through keystile's proxy with a short-lived session token; keystile intercepts TLS with its own CA, adds the credentials of the matching service upstream, refuses hosts that no service allows, and logs every request made with a valid session. The agent never holds a credential.",
          details: [
            '## Skills',
            '',
            `- [keystile-agent](${raw}/skills/keystile-agent/SKILL.md): for an agent that runs behind keystile`,
            `- [keystile-setup](${raw}/skills/keystile-setup/SKILL.md): for an agent that helps a person set keystile up`,
          ].join('\n'),
          optionalLinks: [
            { label: 'Web API', url: `${raw}/docs/openapi.yaml`, description: 'OpenAPI 3.1, written by hand' },
            { label: 'Decisions', url: `${raw}/docs/adr/README.md`, description: 'the architecture decision records, with why keystile is built this way' },
            { label: 'Terraform provider', url: `${raw}/terraform-provider-keystile/README.md`, description: 'managing vaults, credentials, services and agents with Terraform or OpenTofu' },
            { label: 'Architecture for contributors', url: `${raw}/docs/architecture.md`, description: 'the Web API, storage, the provider, the libraries and the development environment' },
            { label: 'Formal specification', url: `${raw}/spec/README.md`, description: "the TLA+ specification of the proxy's rules" },
            { label: 'Contributing', url: `${raw}/CONTRIBUTING.md`, description: 'for changes to keystile' },
            { label: 'Agent instructions', url: `${raw}/AGENTS.md`, description: 'for changes to keystile' },
          ],
        }),
      ],
      sidebar: [
        {
          label: 'Start here',
          items: ['start/getting-started', 'start/install'],
        },
        {
          label: 'Setting up agents',
          items: [
            'agents',
            'agents/claude-code',
            'agents/codex',
            'agents/gh',
            'agents/git',
            'agents/hosts-without-credentials',
            'agents/refused-requests',
            'agents/skills',
          ],
        },
        {
          label: 'Deployment',
          items: [
            'deploy',
            'deploy/keep-agents-apart',
            'deploy/first-start',
            'deploy/master-password',
            'deploy/network',
            'deploy/openid-connect',
            'deploy/oauth-credentials',
            'deploy/systemd',
            'deploy/containers',
            'deploy/postgresql',
            'deploy/several-servers',
            'deploy/backups-and-upgrades',
            'deploy/refused-agents',
            'deploy/request-log',
          ],
        },
        {
          label: 'How it works',
          items: [
            'how-it-works',
            'how-it-works/components',
            'how-it-works/data-model',
            'how-it-works/services',
            'how-it-works/proposals',
            'how-it-works/proxy-flow',
            'how-it-works/oauth-credentials',
            'how-it-works/limits',
            'how-it-works/encryption',
            'how-it-works/authentication',
            'how-it-works/web-ui',
            'how-it-works/request-log',
            'how-it-works/record-of-changes',
          ],
        },
        {
          label: 'Reference',
          items: [
            'reference/cli',
            { label: 'Web API', link: `${repo}/blob/main/docs/openapi.yaml` },
            {
              label: 'Terraform provider',
              link: `${repo}/blob/main/terraform-provider-keystile/README.md`,
            },
            { label: 'Decisions', link: `${repo}/blob/main/docs/adr/README.md` },
            { label: 'Architecture for contributors', link: `${repo}/blob/main/docs/architecture.md` },
          ],
        },
      ],
    }),
  ],
});

// try the required check
