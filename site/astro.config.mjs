// @ts-check
import { defineConfig, passthroughImageService } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightLlmsTxt from 'starlight-llms-txt';

const repo = 'https://github.com/getkeystile/keystile';
const raw = 'https://raw.githubusercontent.com/getkeystile/keystile/main';
const registry = 'https://registry.terraform.io/providers/getkeystile/keystile/latest';

// A sidebar link to another site. It opens in the same tab, as Starlight's own
// links do; custom.css draws the icon, and the name says it to screen readers.
const external = (label, link) => ({
  label,
  link,
  attrs: { 'aria-label': `${label} (external site)` },
});

export default defineConfig({
  site: 'https://getkeystile.github.io',
  base: '/keystile',
  // Images are served as they are: sharp is not called (docs/dependencies.md).
  image: { service: passthroughImageService() },
  // Pages that moved keep their old URLs (AGENTS.md).
  redirects: {
    '/deploy/refused-agents/': '/keystile/agents/refused-requests/',
    '/deploy/request-log/': '/keystile/how-it-works/request-log/#retention',
    '/how-it-works/why-ocaml/': '/keystile/start/why-keystile/#by-the-way-why-ocaml',
  },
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
            { label: 'Terraform provider', url: `${raw}/terraform-provider-keystile/docs/index.md`, description: "the provider's page on the registries, with an example and its settings, for managing vaults, credentials, services and agents with Terraform or OpenTofu" },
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
          items: ['start/why-keystile', 'start/install', 'start/getting-started'],
        },
        {
          label: 'Setting up agents',
          items: [
            'agents',
            'agents/claude-code',
            'agents/codex',
            'agents/gh',
            { slug: 'agents/git', label: 'git' },
            'agents/hosts-without-credentials',
            { slug: 'agents/refused-requests', label: 'Refused requests' },
            { slug: 'agents/skills', label: 'Skills' },
          ],
        },
        {
          // The order a deployment follows. The labels stay short; the titles
          // of the pages say what each one does.
          label: 'Deployment',
          items: [
            'deploy',
            { slug: 'deploy/keep-agents-apart', label: 'Keep agents apart' },
            { slug: 'deploy/systemd', label: 'systemd' },
            { slug: 'deploy/containers', label: 'Containers' },
            { slug: 'deploy/postgresql', label: 'PostgreSQL' },
            { slug: 'deploy/first-start', label: 'First start' },
            { slug: 'deploy/master-password', label: 'Master password' },
            { slug: 'deploy/network', label: 'Network' },
            { slug: 'deploy/openid-connect', label: 'OpenID Connect' },
            { slug: 'deploy/oauth-credentials', label: 'OAuth credentials' },
            { slug: 'deploy/several-servers', label: 'Several servers' },
            { slug: 'deploy/backups-and-upgrades', label: 'Backups and upgrades' },
          ],
        },
        {
          // The path of a request first, then what it touches, then the parts.
          label: 'How it works',
          items: [
            'how-it-works',
            'how-it-works/proxy-flow',
            'how-it-works/services',
            { slug: 'how-it-works/authentication', label: 'Authentication' },
            { slug: 'how-it-works/encryption', label: 'Encryption' },
            'how-it-works/request-log',
            'how-it-works/record-of-changes',
            'how-it-works/proposals',
            'how-it-works/oauth-credentials',
            'how-it-works/web-ui',
            { slug: 'how-it-works/limits', label: 'Limits' },
            'how-it-works/components',
            'how-it-works/data-model',
          ],
        },
        {
          label: 'Reference',
          items: [
            'reference/cli',
            external('Web API', `${repo}/blob/main/docs/openapi.yaml`),
            external('Terraform provider', `${registry}/docs`),
            external('Decisions', `${repo}/blob/main/docs/adr/README.md`),
            external('Architecture for contributors', `${repo}/blob/main/docs/architecture.md`),
          ],
        },
      ],
    }),
  ],
});
