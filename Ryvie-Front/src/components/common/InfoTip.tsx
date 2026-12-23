import React from 'react';
import { FontAwesomeIcon } from '@fortawesome/react-fontawesome';
import { faCircleInfo } from '@fortawesome/free-solid-svg-icons';

/**
 * Icone « i » cliquable qui affiche une explication dans une bulle.
 * Remplace les longs textes d'aide affiches en permanence dans les reglages.
 * Se ferme au second clic, en cliquant ailleurs ou avec Echap.
 */
const InfoTip: React.FC<{
  text: React.ReactNode;
  label?: string;
  size?: number;
  /** Couleur de l'icone au repos (ex. dans un encadre d'alerte) */
  color?: string;
}> = ({ text, label = 'Info', size = 15, color = '#9aa3b2' }) => {
  const [open, setOpen] = React.useState(false);

  return (
    <span style={{ position: 'relative', display: 'inline-flex', alignItems: 'center', verticalAlign: 'middle' }}>
      <button
        type="button"
        aria-label={label}
        aria-expanded={open}
        onClick={(e) => { e.preventDefault(); e.stopPropagation(); setOpen((v) => !v); }}
        onBlur={() => setOpen(false)}
        onKeyDown={(e) => { if (e.key === 'Escape') setOpen(false); }}
        style={{
          background: 'none', border: 'none', padding: 2, margin: 0, cursor: 'pointer',
          color: open ? '#3b6fe0' : color, fontSize: size, lineHeight: 1, display: 'inline-flex',
        }}
      >
        <FontAwesomeIcon icon={faCircleInfo} />
      </button>
      {open && (
        <span
          role="tooltip"
          style={{
            position: 'absolute', top: '100%', left: 0, marginTop: 8, zIndex: 30,
            width: 'min(380px, 80vw)', background: '#1f2937', color: '#fff',
            fontSize: 13, fontWeight: 400, lineHeight: 1.5, textAlign: 'left', textTransform: 'none',
            letterSpacing: 'normal', whiteSpace: 'normal', padding: '10px 12px', borderRadius: 8,
            boxShadow: '0 6px 20px rgba(0,0,0,0.18)',
          }}
        >
          {text}
        </span>
      )}
    </span>
  );
};

export default InfoTip;
