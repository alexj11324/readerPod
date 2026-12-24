import { render } from 'preact';
import './style.css';
import { App } from './App';

const container = document.getElementById('app');
if (container) {
  render(<App />, container);
}
