<script lang="ts">
  /* a counter
     over lines */
  let count: number = 0;
  const greet = (name: string) => `Hello ${name}`;
</script>

<!-- markup -->
{#if count > 0}
  <button class="big" on:click={() => count++}>Clicked {count} times</button>
{:else}
  <p>Not yet &amp; never</p>
{/if}
{@html greet("you")}

<style>
  button {
    color: red;
    padding: 4px;
  }
</style>
