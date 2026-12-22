<script lang="ts">
  // Pushes a test notification to the administrator's own devices, and says how
  // each push service answered.
  import { t } from '$lib/stores/i18n.js';
  import { addToast } from '$lib/stores/toast.js';
  import { ApiError } from '$lib/api/client.js';
  import { sendTestPush, type PushTestDevice } from '$lib/api/admin.js';
  import Button from '$lib/components/ui/Button.svelte';
  import SettingRow from '$lib/components/settings/SettingRow.svelte';
  import SettingsSection from '$lib/components/settings/SettingsSection.svelte';

  let { disabled = false }: { disabled?: boolean } = $props();

  let busy = $state(false);
  let devices = $state<PushTestDevice[] | null>(null);

  async function send() {
    busy = true;
    try {
      devices = (await sendTestPush()).devices;
    } catch (e) {
      const off = e instanceof ApiError && e.body?.error === 'push.disabled';
      addToast($t(off ? 'push.server_off' : 'admin_settings.push_test.error'), 'error');
    } finally {
      busy = false;
    }
  }
</script>

<SettingsSection title={$t('admin_settings.push_test.title')}>
  <SettingRow label={$t('admin_settings.push_test.label')} help={$t('admin_settings.push_test.help')}>
    <Button size="sm" variant="outline" loading={busy} {disabled} onclick={send}>
      {$t('admin_settings.push_test.send')}
    </Button>
  </SettingRow>
  <div class="results" role="status">
    {#if devices?.length === 0}
      <p>{$t('admin_settings.push_test.no_devices')}</p>
    {:else if devices}
      <ul>
        {#each devices as device, i (i)}
          <li>
            <bdi>{device.service}</bdi>: {$t(`admin_settings.push_test.${device.status}`)}
            {#if device.detail}<bdi>({device.detail})</bdi>{/if}
          </li>
        {/each}
      </ul>
    {/if}
  </div>
</SettingsSection>

<style>
  .results:not(:empty) {
    font-size: var(--text-sm);
    color: var(--color-text-secondary);
  }

  .results p,
  .results ul {
    margin: 0;
    padding: 0 var(--space-5) var(--space-4);
    list-style: none;
  }
</style>
