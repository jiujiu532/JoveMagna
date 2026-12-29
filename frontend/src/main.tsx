import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import '@fontsource-variable/noto-sans-sc'
import './index.css'
import App from './App'
import { OwnerGate } from './owner/OwnerGate'

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <OwnerGate>
      <App />
    </OwnerGate>
  </StrictMode>,
)
