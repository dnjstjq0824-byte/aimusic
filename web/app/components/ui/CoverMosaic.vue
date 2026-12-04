<template>
  <div
    class="shrink-0 overflow-hidden rounded-xl border border-surface-border"
    :class="[boxClass, src ? '' : 'grid grid-cols-2 gap-0.5']"
    role="img"
    :aria-label="t('player.mosaic', { title })"
  >
    <img
      v-if="src"
      :src="src"
      :alt="title"
      loading="lazy"
      decoding="async"
      class="h-full w-full object-cover"
    >
    <template v-else>
      <UiCoverArt
        v-for="(seed, i) in cells"
        :key="`${seed}-${i}`"
        :seed="seed"
        :title="title"
        size="xs"
        rounded="md"
        class="!h-full !w-full !rounded-none !border-0"
      />
    </template>
  </div>
</template>

<script setup lang="ts">
import { computed } from 'vue';
import UiCoverArt from '@/components/ui/UiCoverArt.vue';

const { t } = useI18n();

// 2x2 mosaic of generative covers (playlist cards, UI §3.4); an
// owner-uploaded cover (src) replaces the mosaic wherever one exists.
const props = withDefaults(
  defineProps<{
    seeds: string[];
    src?: string | null;
    title?: string;
    size?: 'xs' | 'sm' | 'md' | 'lg';
  }>(),
  { src: null, title: 'AVIBE', size: 'md' },
);

const cells = computed(() => {
  const out = [...props.seeds].slice(0, 4);
  while (out.length < 4) out.push(`${props.title}-fill-${out.length}`);
  return out;
});

const boxClass = computed(() => {
  switch (props.size) {
    case 'xs': return 'h-11 w-11 !rounded-lg';
    case 'sm': return 'h-20 w-20';
    case 'lg': return 'h-52 w-52';
    default: return 'h-40 w-40';
  }
});
</script>
