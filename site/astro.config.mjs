// @ts-check
import { defineConfig, passthroughImageService } from 'astro/config';
import starlight from '@astrojs/starlight';

const repo = 'https://github.com/getkeystile/keystile';

export default defineConfig({
  site: 'https://getkeystile.github.io',
  base: '/keystile',
  // Images are served as they are, so that the build does not need sharp.
  image: { service: passthroughImageService() },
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
            'deploy/master-password',
            'deploy/network',
            'deploy/openid-connect',
            'deploy/systemd',
            'deploy/containers',
            'deploy/postgresql',
            'deploy/backups-and-upgrades',
          ],
        },
        {
          label: 'How it works',
          items: ['how-it-works', 'how-it-works/security'],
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
          ],
        },
      ],
    }),
  ],
});
