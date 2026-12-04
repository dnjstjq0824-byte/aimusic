<template>
  <!-- Global player chrome shared by the listener layout and the consoles
       (studio/admin/business). Client-only: the queue restores from storage.
       The bar appears once something is loaded (no idle bar). -->
  <ClientOnly>
    <!-- Keeps the page's last content/footer clear of the fixed bar. -->
    <div v-if="spacer && player.currentTrack" class="h-20 sm:h-28" aria-hidden="true" data-testid="player-spacer" />
    <GlobalPlayerBar
      v-if="player.currentTrack"
      :above-tab-bar="aboveTabBar"
      @toggle-queue="queueOpen = !queueOpen"
      @expand="fullscreenOpen = true"
    />
    <QueueDrawer v-if="queueOpen" @close="queueOpen = false" />
    <FullscreenPlayer v-if="fullscreenOpen" @close="fullscreenOpen = false" />
  </ClientOnly>
</template>

<script setup lang="ts">
import { defineAsyncComponent, onMounted, ref } from 'vue';
import { usePlayerStore } from '@/stores/playerStore';

withDefaults(
  defineProps<{
    /** Lift the bar above the mobile tab bar below lg (listener layout only). */
    aboveTabBar?: boolean;
    /** Render an in-flow spacer the height of the bar (layouts without bottom padding for it). */
    spacer?: boolean;
  }>(),
  { aboveTabBar: true, spacer: false },
);

// Player UI loads on first use (bundle diet): all three are v-if gated.
const GlobalPlayerBar = defineAsyncComponent(() => import('@/components/player/GlobalPlayerBar.vue'));
const QueueDrawer = defineAsyncComponent(() => import('@/components/player/QueueDrawer.vue'));
const FullscreenPlayer = defineAsyncComponent(() => import('@/components/player/FullscreenPlayer.vue'));

const player = usePlayerStore();
const queueOpen = ref(false);
const fullscreenOpen = ref(false);

// The queue/volume from the last visit come back after hydration (paused).
// Idempotent, so a layout switch (app <-> console) does not re-run it.
onMounted(() => player.restore());
</script>
