import { defineConfig } from 'vite'

export default defineConfig(({ mode }) => {
  const production = mode === 'production'
  const filename = production ? 'assets/[name]-[hash]' : 'assets/[name]'
  return {
    base: '/build/',
    build: {
      outDir: production ? 'dist' : 'dist-dev',
      manifest: true,
      modulePreload: false,
      rolldownOptions: {
        input: 'src/main.js',
        output: {
          entryFileNames: filename + '.js',
          chunkFileNames: filename + '.js',
          assetFileNames: filename + '[extname]',
        },
      },
    },
  }
})
