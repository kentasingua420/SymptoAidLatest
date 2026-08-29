/**
 * SymptoAid — Public Landing & APK Download Page Scripts
 */

document.addEventListener('DOMContentLoaded', () => {
  // --------------------------------------------------------------------------
  // 1. FAQ Accordion Toggle
  // --------------------------------------------------------------------------
  const faqItems = document.querySelectorAll('.faq-item');
  faqItems.forEach(item => {
    const question = item.querySelector('.faq-question');
    question.addEventListener('click', () => {
      const isActive = item.classList.contains('active');
      
      // Close other open accordions
      faqItems.forEach(other => other.classList.remove('active'));
      
      // Toggle current
      if (!isActive) {
        item.classList.add('active');
      }
    });
  });

  // --------------------------------------------------------------------------
  // 2. Install Guide Modal
  // --------------------------------------------------------------------------
  const modal = document.getElementById('install-modal');
  const openBtn = document.getElementById('open-guide-btn');
  const ctaGuideBtn = document.getElementById('cta-guide-btn');
  const closeBtn = document.getElementById('close-modal-btn');
  const gotItBtn = document.getElementById('modal-got-it-btn');

  const openModal = () => {
    if (modal) {
      modal.classList.add('open');
      document.body.style.overflow = 'hidden';
    }
  };

  if (openBtn) openBtn.addEventListener('click', openModal);
  if (ctaGuideBtn) ctaGuideBtn.addEventListener('click', openModal);

  const closeModal = () => {
    if (modal) {
      modal.classList.remove('open');
      document.body.style.overflow = '';
    }
  };

  if (closeBtn) closeBtn.addEventListener('click', closeModal);
  if (gotItBtn) gotItBtn.addEventListener('click', closeModal);

  if (modal) {
    modal.addEventListener('click', (e) => {
      if (e.target === modal) {
        closeModal();
      }
    });

    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && modal.classList.contains('open')) {
        closeModal();
      }
    });
  }

  // --------------------------------------------------------------------------
  // 3. Download Button UX Indicator
  // --------------------------------------------------------------------------
  const downloadButtons = document.querySelectorAll('a[href="/download/app"]');
  downloadButtons.forEach(btn => {
    btn.addEventListener('click', () => {
      const originalText = btn.innerHTML;
      btn.style.opacity = '0.75';
      setTimeout(() => {
        btn.style.opacity = '1';
      }, 2000);
    });
  });
});
