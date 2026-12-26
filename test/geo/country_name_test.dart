import 'package:explore_journal/data/iso_countries.dart';
import 'package:explore_journal/services/geo/flag_emoji.dart';
import 'package:flutter_test/flutter_test.dart';

/// 「点亮地图」用的世界国界（johan/world.geo.json）里出现的全部名字。
const _worldNames = [
  'Afghanistan', 'Angola', 'Albania', 'United Arab Emirates', 'Argentina',
  'Armenia', 'Australia', 'Austria', 'Azerbaijan', 'Burundi', 'Belgium',
  'Benin', 'Burkina Faso', 'Bangladesh', 'Bulgaria', 'The Bahamas',
  'Bosnia and Herzegovina', 'Belarus', 'Belize', 'Bolivia',
  'Brazil', 'Brunei', 'Bhutan', 'Botswana', 'Central African Republic',
  'Canada', 'Switzerland', 'Chile', 'China', 'Ivory Coast', 'Cameroon',
  'Democratic Republic of the Congo', 'Republic of the Congo', 'Colombia',
  'Costa Rica', 'Cuba', 'Northern Cyprus', 'Cyprus', 'Czech Republic',
  'Germany', 'Djibouti', 'Denmark', 'Dominican Republic', 'Algeria',
  'Ecuador', 'Egypt', 'Eritrea', 'Spain', 'Estonia', 'Ethiopia', 'Finland',
  'Fiji', 'France', 'Gabon', 'United Kingdom', 'Georgia',
  'Ghana', 'Guinea', 'Gambia', 'Guinea Bissau', 'Equatorial Guinea', 'Greece',
  'Greenland', 'Guatemala', 'French Guiana', 'Guyana', 'Honduras', 'Croatia',
  'Haiti', 'Hungary', 'Indonesia', 'India', 'Ireland', 'Iran', 'Iraq',
  'Iceland', 'Israel', 'Italy', 'Jamaica', 'Jordan', 'Japan', 'Kazakhstan',
  'Kenya', 'Kyrgyzstan', 'Cambodia', 'South Korea', 'Kosovo', 'Kuwait',
  'Laos', 'Lebanon', 'Liberia', 'Libya', 'Sri Lanka', 'Lesotho', 'Lithuania',
  'Luxembourg', 'Latvia', 'Morocco', 'Moldova', 'Madagascar', 'Mexico',
  'Macedonia', 'Mali', 'Malta', 'Myanmar', 'Montenegro', 'Mongolia',
  'Mozambique', 'Mauritania', 'Malawi', 'Malaysia', 'Namibia',
  'New Caledonia', 'Niger', 'Nigeria', 'Nicaragua', 'Netherlands', 'Norway',
  'Nepal', 'New Zealand', 'Oman', 'Pakistan', 'Panama', 'Peru',
  'Philippines', 'Papua New Guinea', 'Poland', 'Puerto Rico', 'North Korea',
  'Portugal', 'Paraguay', 'Qatar', 'Romania', 'Russia', 'Rwanda',
  'Western Sahara', 'Saudi Arabia', 'Sudan', 'South Sudan', 'Senegal',
  'Solomon Islands', 'Sierra Leone', 'El Salvador', 'Somaliland', 'Somalia',
  'Republic of Serbia', 'Suriname', 'Slovakia', 'Slovenia', 'Sweden',
  'Swaziland', 'Syria', 'Chad', 'Togo', 'Thailand', 'Tajikistan',
  'Turkmenistan', 'East Timor', 'Trinidad and Tobago', 'Tunisia', 'Turkey',
  'Taiwan', 'United Republic of Tanzania', 'Uganda', 'Ukraine', 'Uruguay',
  'United States of America', 'Uzbekistan', 'Venezuela', 'Vietnam', 'Vanuatu',
  'West Bank', 'Yemen', 'South Africa', 'Zambia', 'Zimbabwe', //
];

void main() {
  test('世界国界里的英文名都能对上表里的中文名，不同的国家不会对成一个', () {
    final known = {
      for (final list in kContinents.values)
        for (final c in list) c.name
    };
    final seen = <String, String>{};
    for (final n in _worldNames) {
      final name = countryNameFor(n);
      expect(known, contains(name), reason: n);
      // 国界数据把这两处单画了一块，算在原来的国家里。
      if (n == 'Northern Cyprus' || n == 'Somaliland') continue;
      expect(seen[name], isNull, reason: '$n 和 ${seen[name]} 都成了 $name');
      seen[name] = n;
    }
  });

  test('地名服务的各种写法归成一个；认不出的原样留着', () {
    expect(countryNameFor('日本'), '日本');
    expect(countryNameFor('中华人民共和国'), '中国');
    expect(countryNameFor('中国香港特别行政区'), '香港');
    expect(countryNameFor('Bermuda'), 'Bermuda');
    expect(countryNameFor(''), '');
  });
}
