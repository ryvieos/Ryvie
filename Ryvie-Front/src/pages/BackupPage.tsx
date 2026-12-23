import React from 'react';
import '../styles/pages/Settings.css';
import { useNavigate } from 'react-router-dom';
import BackupSettings from '../components/settings/BackupSettings';
import { getCurrentAccessMode } from '../utils/detectAccessMode';
import { useLanguage } from '../contexts/LanguageContext';

/**
 * Page « Gérer les sauvegardes » (ouverte depuis Réglages → Sauvegardes).
 * Réservée aux admins : le backend refuse les autres (403), le message s'affiche alors dans la page.
 */
const BackupPage: React.FC = () => {
  const navigate = useNavigate();
  const { t } = useLanguage();
  const accessMode = React.useMemo(() => {
    // même repli que la page Réglages
    return getCurrentAccessMode() || 'remote';
  }, []);

  return (
    <div className="settings-container">
      <div className="settings-header">
        <button className="back-btn" onClick={() => navigate('/settings')}>
          ← {t('common.back')}
        </button>
        <h1>{t('settings.backup.section')}</h1>
      </div>
      <section className="settings-section">
        <BackupSettings accessMode={accessMode} />
      </section>
    </div>
  );
};

export default BackupPage;
