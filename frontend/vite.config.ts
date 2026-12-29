import path from 'path'
import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'

export default defineConfig({
  plugins: [react(), tailwindcss()],
  resolve: {
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },
  server: {
    port: 5173,
    proxy: {
      '/api': {
        target: 'http://127.0.0.1:5000',
        // 保留浏览器当前 Host，供站主接口核对同源请求。
        changeOrigin: false,
      },
    },
  },
  build: {
    outDir: '../cmd/jovecomic/dist',
    emptyOutDir: true,
    sourcemap: false,
  },
})
